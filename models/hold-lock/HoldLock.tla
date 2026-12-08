------------------------------ MODULE HoldLock ------------------------------
(***************************************************************************)
(* The lock of skills/orchestrate/scripts/hold.sh and the hold file it     *)
(* guards, after #521 and #522: <state dir>/holds.flock, a kernel flock,   *)
(* and, held under it, <state dir>/holds.lock, a directory with the        *)
(* holder's pid and start time; <state dir>/holds, rewritten whole (tmp    *)
(* file, then mv) by `add` and by the releases of `release` and            *)
(* `check --release`.                                                      *)
(*                                                                         *)
(* lock: up to 50 rounds 0.1 s apart: try the flock (non-blocking); once   *)
(*   held, mkdir holds.lock and write start, then pid; if the mkdir fails, *)
(*   lock_busy judges the dir: read pid and start; a pid whose process is  *)
(*   alive (same start time) is busy, a pid-less dir is busy until it is   *)
(*   over 10 minutes old; else re-read pid and start, and only if they are  *)
(*   unchanged remove the dir (bury, below); then mkdir again. A busy round *)
(*   may be the last: exit 4. The flock is kept across rounds once held.   *)
(* unlock (EXIT trap, and after each release of check --release): remove   *)
(*   the dir (bury) while pid and start are this run's own; close fd 9    *)
(*   (the kernel drops the flock, as it does when the run dies).           *)
(* The removal is two steps, and a kill may land between them (#531).     *)
(*   Tomb = TRUE, the script: bury, mv of the dir to a tombstone           *)
(*   holds.lock.dead.<pid>.<random> (the path is free at once), then rm    *)
(*   -rf of the tombstone; on taking the flock a run sweeps the tombstones *)
(*   left (sweep). Tomb = FALSE, before #531: rm -f pid start, then rmdir: *)
(*   a kill between them leaves a pid-less dir at the path, which every    *)
(*   run waits on (exit 4) until it is 10 minutes old.                     *)
(* add: lock; rewrite the file with the PR's new line; log; unlock.        *)
(* check --release: rows=$(parsed) with no lock (an empty list exits 0);   *)
(*   evaluate each row's condition with no lock; for a met one: lock, read *)
(*   the PR's row again and release it only if it is byte for byte the    *)
(*   row judged (else print kept: or not held:), unlock.                   *)
(*                                                                         *)
(* One PR. Its hold is "none", "met" (a condition check would find met,    *)
(* e.g. main-green with no MAIN_RED) or "unmet" (e.g. owner). A process    *)
(* is an `add` of a met or of an unmet hold, or a `check --release`        *)
(* (Roles). The rewrite is one step (mv is atomic). The evaluation of a    *)
(* condition reads GitHub or the state dir; here it is decided by the row  *)
(* read, which is what the script evaluates. The compare of check is of    *)
(* the hold's kind: an add that writes a met hold over a met hold may      *)
(* change the line (since:), and then the script keeps it, but releasing   *)
(* it would only release a met hold.                                       *)
(*                                                                         *)
(* Ghost (0) is a holder that died before the model starts: holds.lock may *)
(* start out its, with or without its pid (InitLock). Age is a flag that   *)
(* may turn on for a pid-less dir whose maker is dead (a live run writes   *)
(* its pid at once). PID reuse is not modelled: the start time compare is  *)
(* the one of device-lock.sh, checked in models/device-lock. Older copies  *)
(* (no flock) are not modelled: see models/README.md. With Flock = FALSE   *)
(* the flock always succeeds and excludes nobody: the dir alone.           *)
(***************************************************************************)
EXTENDS Integers, FiniteSets

CONSTANTS
  N,          \* number of hold.sh processes
  Roles,      \* the roles a process may have: subset of {"add_met", "add_unmet", "check"}
  InitHolds,  \* the hold at the start: subset of {"none", "met", "unmet"}
  InitLock,   \* holds.lock at the start: subset of {"free", "dead_pid", "dead_nopid"}
  Deaths,     \* may a process be killed (kill -9, no EXIT trap) at any step?
  Flock,      \* TRUE: the script; FALSE: no flock, the dir alone (evidence only)
  Tomb        \* TRUE: release by tombstone (#531); FALSE: rm -f pid start, then rmdir

Procs == 1..N
Ghost == 0
None  == -1

VARIABLES
  flk,     \* the flock's holder, or None
  dirMk,   \* the maker of the dir at holds.lock, or None
  dirPid,  \* the dir has its maker's pid (and start)
  aged,    \* the dir is over 10 minutes old
  hold,    \* the PR's hold in the hold file
  alive,   \* per process
  pc,      \* per process
  role,    \* per process
  rd,      \* per process: the hold check read, and judged, with no lock
  jd,      \* per process: the owner lock_busy read: [mk, pid]
  bad,     \* ghost: a release removed a hold whose condition is unmet
  broke,   \* ghost: lock_busy removed the dir of a live process
  wedged,  \* ghost: a process exited 4 while no live process held the lock
  half,    \* Tomb = FALSE: the process that removed the pid of the dir at the path, not yet its rmdir, or None
  tombs,   \* Tomb = TRUE: the processes whose tombstone is left
  swept    \* ghost: a sweep removed the tombstone of a live process

vars == <<flk, dirMk, dirPid, aged, hold, alive, pc, role, rd, jd, bad, broke, wedged, half, tombs, swept>>
New == <<half, tombs, swept>>

Holds == {"none", "met", "unmet"}
NoJd  == [mk |-> None, pid |-> FALSE]

Init == /\ flk = None
        /\ \E l \in InitLock :
             /\ dirMk = IF l = "free" THEN None ELSE Ghost
             /\ dirPid = (l = "dead_pid")
        /\ aged = FALSE
        /\ hold \in InitHolds
        /\ alive = [p \in Procs |-> TRUE]
        /\ role \in [Procs -> Roles]
        /\ pc = [p \in Procs |-> IF role[p] = "check" THEN "parse" ELSE "flock"]
        /\ rd = [p \in Procs |-> "none"]
        /\ jd = [p \in Procs |-> NoJd]
        /\ bad = FALSE /\ broke = FALSE /\ wedged = FALSE
        /\ half = None /\ tombs = {} /\ swept = FALSE

Go(p, l) == pc' = [pc EXCEPT ![p] = l]
Exit(p)  == Go(p, "done") /\ alive' = [alive EXCEPT ![p] = FALSE]
Live(m)  == m \in Procs /\ alive[m]
\* A process gives up (exit 4): the kernel drops its flock. A wedge when nobody live holds it.
GiveUp(p) == /\ Exit(p)
             /\ flk' = IF flk = p THEN None ELSE flk
             /\ wedged' = (wedged \/ ~((flk # p /\ Live(flk)) \/ Live(dirMk)
                                       \/ (dirMk # None /\ ~dirPid /\ ~aged)))

\* rows=$(parsed): read the hold file, unlocked. No row: exit 0.
Parse(p) == /\ pc[p] = "parse"
            /\ rd' = [rd EXCEPT ![p] = hold]
            /\ IF hold = "none" THEN Exit(p) ELSE Go(p, "eval") /\ UNCHANGED alive
            /\ UNCHANGED <<flk, dirMk, dirPid, aged, hold, role, jd, bad, broke, wedged>> /\ UNCHANGED New

\* The condition of the row read, with no lock: met takes the lock, else the run ends.
Eval(p) == /\ pc[p] = "eval"
           /\ IF rd[p] = "met" THEN Go(p, "flock") /\ UNCHANGED alive ELSE Exit(p)
           /\ UNCHANGED <<flk, dirMk, dirPid, aged, hold, role, rd, jd, bad, broke, wedged>> /\ UNCHANGED New

\* flock_try: take the flock if nobody has it; else sleep and retry, or give up. Taken (Tomb):
\* sweep, rm -rf of every tombstone left.
FlockTry(p) == /\ pc[p] = "flock"
               /\ IF ~Flock \/ flk = None
                    THEN /\ flk' = IF Flock THEN p ELSE flk
                         /\ Go(p, "mkdir") /\ UNCHANGED <<alive, wedged, half>>
                         /\ IF Tomb THEN /\ tombs' = {}
                                         /\ swept' = (swept \/ \E b \in tombs : Live(b))
                                    ELSE UNCHANGED <<tombs, swept>>
                    ELSE \/ UNCHANGED <<flk, pc, alive, wedged>> /\ UNCHANGED New
                         \/ GiveUp(p) /\ UNCHANGED New
               /\ UNCHANGED <<dirMk, dirPid, aged, hold, role, rd, jd, bad, broke>>

\* mkdir holds.lock; failed: lock_busy.
Mkdir(p) == /\ pc[p] = "mkdir"
            /\ IF dirMk = None
                 THEN dirMk' = p /\ dirPid' = FALSE /\ aged' = FALSE /\ Go(p, "own")
                 ELSE UNCHANGED <<dirMk, dirPid, aged>> /\ Go(p, "read")
            /\ UNCHANGED <<flk, hold, alive, role, rd, jd, bad, broke, wedged>> /\ UNCHANGED New

\* Write start, then pid, into the dir at the path; own_lock reads them back.
Own(p) == /\ pc[p] = "own"
          /\ dirPid' = (dirMk = p \/ dirPid)
          /\ Go(p, IF role[p] = "check" THEN "cmp" ELSE "rewrite")
          /\ UNCHANGED <<flk, dirMk, aged, hold, alive, role, rd, jd, bad, broke, wedged>> /\ UNCHANGED New

\* lock_busy: [[ -d ]] (gone: mkdir again), then read pid and start.
Read(p) == /\ pc[p] = "read"
           /\ IF dirMk = None
                THEN Go(p, "mkdir") /\ UNCHANGED jd
                ELSE /\ jd' = [jd EXCEPT ![p] = [mk |-> dirMk, pid |-> dirPid]]
                     /\ Go(p, "judge")
           /\ UNCHANGED <<flk, dirMk, dirPid, aged, hold, alive, role, rd, bad, broke, wedged>> /\ UNCHANGED New

\* A pid whose holder lives, or a pid-less dir under 10 min: busy (retry or exit 4).
\* Else go on to the re-read. The liveness and the age are read now, after the read.
Judge(p) == /\ pc[p] = "judge"
            /\ LET busy == IF jd[p].pid THEN Live(jd[p].mk) ELSE ~aged
               IN IF busy
                    THEN \/ Go(p, "mkdir") /\ UNCHANGED <<flk, alive, wedged>>
                         \/ GiveUp(p)
                    ELSE Go(p, "reread") /\ UNCHANGED <<flk, alive, wedged>>
            /\ UNCHANGED <<dirMk, dirPid, aged, hold, role, rd, jd, bad, broke>> /\ UNCHANGED New

\* Re-read pid and start: unchanged goes on to the removal, else busy (mkdir again).
\* The files say only who wrote the pid: two pid-less dirs, or no dir, read the same.
Reread(p) == /\ pc[p] = "reread"
             /\ LET same == IF jd[p].pid THEN dirMk = jd[p].mk /\ dirPid
                                         ELSE dirMk = None \/ ~dirPid
                IN Go(p, IF same THEN "rm" ELSE "mkdir")
             /\ UNCHANGED <<flk, dirMk, dirPid, aged, hold, alive, role, rd, jd, bad, broke, wedged>> /\ UNCHANGED New

\* The removal's first step, on whatever dir is at the path now. Tomb: mv it to this run's
\* tombstone (no dir: mv fails, busy). Else: rm -f pid start. Brk: a break (lock_busy), not unlock.
Rm1(p, next, Brk) == /\ broke' = (broke \/ (Brk /\ Live(dirMk)))
                     /\ IF Tomb
                          THEN /\ dirMk' = None /\ dirPid' = FALSE /\ aged' = FALSE
                               /\ tombs' = IF dirMk # None THEN tombs \cup {p} ELSE tombs
                               /\ UNCHANGED half
                          ELSE /\ dirPid' = FALSE /\ half' = IF dirMk # None THEN p ELSE half
                               /\ UNCHANGED <<dirMk, aged, tombs>>
                     /\ Go(p, next)
                     /\ UNCHANGED swept
\* The second step. Tomb: rm -rf of this run's tombstone. Else: rmdir of the dir at the path
\* now, which fails on a dir with a pid in it.
Rm2(p, next, Brk) == /\ IF Tomb
                          THEN tombs' = tombs \ {p} /\ UNCHANGED <<dirMk, dirPid, aged, half, broke>>
                          ELSE /\ IF dirMk # None /\ ~dirPid
                                    THEN /\ broke' = (broke \/ (Brk /\ Live(dirMk)))
                                         /\ dirMk' = None /\ aged' = FALSE
                                    ELSE UNCHANGED <<dirMk, aged, broke>>
                               /\ half' = None
                               /\ UNCHANGED <<dirPid, tombs>>
                     /\ Go(p, next)
                     /\ UNCHANGED swept
Others == <<flk, hold, alive, role, rd, jd, bad, wedged>>

\* lock_busy's removal, then mkdir again.
Rm(p) == /\ pc[p] = "rm" /\ Rm1(p, "rm2", TRUE) /\ UNCHANGED Others
Rm2b(p) == /\ pc[p] = "rm2" /\ Rm2(p, "mkdir", TRUE) /\ UNCHANGED Others

\* add: rewrite "$pr" "$line" (mv of the new file), then the log line.
Rewrite(p) == /\ pc[p] = "rewrite"
              /\ hold' = IF role[p] = "add_met" THEN "met" ELSE "unmet"
              /\ Go(p, "unrm")
              /\ UNCHANGED <<flk, dirMk, dirPid, aged, alive, role, rd, jd, bad, broke, wedged>> /\ UNCHANGED New

\* check, holding the lock: the PR's row again; the one judged goes to release_one.
Cmp(p) == /\ pc[p] = "cmp"
          /\ Go(p, IF hold = rd[p] THEN "relrm" ELSE "unrm")
          /\ UNCHANGED <<flk, dirMk, dirPid, aged, hold, alive, role, rd, jd, bad, broke, wedged>> /\ UNCHANGED New

\* release_one: rewrite "$1", the file without the PR's line.
RelRm(p) == /\ pc[p] = "relrm"
            /\ bad' = (bad \/ hold = "unmet")
            /\ hold' = "none"
            /\ Go(p, "unrm")
            /\ UNCHANGED <<flk, dirMk, dirPid, aged, alive, role, rd, jd, broke, wedged>> /\ UNCHANGED New

\* unlock: remove the dir while its pid and start are this run's own.
UnRm(p) == /\ pc[p] = "unrm"
           /\ IF dirMk = p /\ dirPid
                THEN Rm1(p, "unrm2", FALSE)
                ELSE Go(p, "unfl") /\ UNCHANGED <<dirMk, dirPid, aged, broke>> /\ UNCHANGED New
           /\ UNCHANGED Others
UnRm2(p) == /\ pc[p] = "unrm2" /\ Rm2(p, "unfl", FALSE) /\ UNCHANGED Others

\* exec 9>&-: the kernel drops the flock; the run ends.
UnFl(p) == /\ pc[p] = "unfl"
           /\ flk' = IF flk = p THEN None ELSE flk
           /\ Exit(p)
           /\ UNCHANGED <<dirMk, dirPid, aged, hold, role, rd, jd, bad, broke, wedged>> /\ UNCHANGED New

\* kill -9: no trap; the kernel drops its flock, its dir and its tombstone stay.
Die(p) == /\ Deaths /\ pc[p] \notin {"done", "dead"}
          /\ Go(p, "dead") /\ alive' = [alive EXCEPT ![p] = FALSE]
          /\ flk' = IF flk = p THEN None ELSE flk
          /\ UNCHANGED <<dirMk, dirPid, aged, hold, role, rd, jd, bad, broke, wedged>> /\ UNCHANGED New

\* A pid-less dir whose maker is dead grows over 2 minutes old.
Age == /\ dirMk # None /\ ~dirPid /\ ~aged /\ ~Live(dirMk)
       /\ aged' = TRUE
       /\ UNCHANGED <<flk, dirMk, dirPid, hold, alive, pc, role, rd, jd, bad, broke, wedged>> /\ UNCHANGED New

Next == \/ Age
        \/ \E p \in Procs : \/ Parse(p) \/ Eval(p) \/ FlockTry(p) \/ Mkdir(p) \/ Own(p)
                            \/ Read(p) \/ Judge(p) \/ Reread(p) \/ Rm(p) \/ Rm2b(p) \/ Rewrite(p)
                            \/ Cmp(p) \/ RelRm(p) \/ UnRm(p) \/ UnRm2(p) \/ UnFl(p) \/ Die(p)

Spec == Init /\ [][Next]_vars

TypeOK == /\ flk \in Procs \cup {None}
          /\ dirMk \in Procs \cup {Ghost, None}
          /\ dirPid \in BOOLEAN /\ aged \in BOOLEAN
          /\ hold \in Holds
          /\ rd \in [Procs -> Holds]
          /\ bad \in BOOLEAN /\ broke \in BOOLEAN /\ wedged \in BOOLEAN
          /\ half \in Procs \cup {None} /\ tombs \subseteq Procs /\ swept \in BOOLEAN

\* ---- properties --------------------------------------------------------------
Held == {"own", "rewrite", "cmp", "relrm", "unrm"}
\* At most one process between its mkdir and its unlock.
MutualExclusion == Cardinality({p \in Procs : pc[p] \in Held}) <= 1

\* A break removes only a dead holder's dir: never a live one's (the double break of #520, #523).
NoLiveBreak == ~broke

\* A release by `check --release` removes only a hold whose condition is met.
ReleasesOnlyMet == ~bad

\* Bounded proxy for "a lock left by a dead holder is freed": a run gives up (exit 4) only while a
\* live process holds the flock or the dir, or the dir is pid-less and under 2 minutes old.
DeadHolderReclaimable == ~wedged

\* #531: a removal cut in half by a kill never leaves the dir at the path. A pid-less dir there
\* whose remover is dead is waited on by every run, exit 4, until it is 10 minutes old (which
\* DeadHolderReclaimable allows, as it must for a run killed before its pid write).
NoStrandedLock == half = None \/ Live(half)

\* A sweep removes only the tombstone of a dead run, never one a live run is still removing.
NoLiveSweep == ~swept

Alias == [ pc    |-> pc,
           role  |-> role,
           flock |-> IF flk = None THEN "free" ELSE <<"held by", flk>>,
           lock  |-> IF dirMk = None THEN "absent"
                     ELSE <<"dir of", dirMk, IF dirPid THEN "pid" ELSE "no pid",
                            IF aged THEN "old" ELSE "new">>,
           hold  |-> hold,
           read  |-> rd,
           tombs |-> tombs,
           alive |-> alive ]
=============================================================================
