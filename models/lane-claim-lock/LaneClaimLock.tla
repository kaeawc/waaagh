---------------------------- MODULE LaneClaimLock ----------------------------
(***************************************************************************)
(* The lock of skills/orchestrate/scripts/lane-claim.sh (with_lock), which *)
(* serializes `add` (check, then append to lanes.tsv) and `set` (rewrite  *)
(* lanes.tsv), after #520: <state dir>/.lanes.flock, a kernel flock on    *)
(* fd 9, and, held under it, <state dir>/.lanes.lock, a directory with    *)
(* the holder's pid and start time (older copies still wait on it).       *)
(*                                                                         *)
(* with_lock, up to ORCHESTRATE_LANE_CLAIM_WAIT * 10 rounds 0.1 s apart:  *)
(*   try the flock (non-blocking); once held, keep it across rounds.       *)
(*   take_dir: mkdir .lanes.lock; if that fails, lock_busy judges the dir: *)
(*   read pid and start; a pid whose process is alive (same start time)    *)
(*   is busy, a pid-less dir is busy until it is over 10 minutes old; else *)
(*   re-read pid and start and, only if they are unchanged, remove the    *)
(*   dir (bury, below), then mkdir again at once. A busy round may be the  *)
(*   last:                                                                 *)
(*   exit 4. Then write start, then pid, check them (own_lock) and run the *)
(*   command (check_and append, or set_status).                            *)
(* unlock (EXIT trap): remove the dir (bury) while pid and start are this *)
(*   run's own; close fd 9 (the kernel drops the flock, as it              *)
(*   does when the run dies). The command's children run with fd 9 closed, *)
(*   so none keeps the flock after the run ends (the question of           *)
(*   models/mkdir-lock FlockLock_inherit_orphan.cfg; not modelled here).   *)
(* The removal is two steps, and a kill may land between them (#531).     *)
(*   Tomb = TRUE, the script: bury, mv of the dir to a tombstone           *)
(*   .lanes.lock.dead.<pid>.<random> (the path is free at once), then rm  *)
(*   -rf of the tombstone; on taking the flock a run sweeps the tombstones *)
(*   left (sweep). Tomb = FALSE, before #531: rm -f pid start, then rmdir: *)
(*   a kill between them leaves a pid-less dir at the path, which every    *)
(*   run waits on (exit 4) until it is 10 minutes old.                     *)
(*                                                                         *)
(* One step = one file-system operation or one test of a value read       *)
(* earlier. A dir is named by the process that made it (each makes at     *)
(* most one); Ghost (0) is a holder that died before the model starts:    *)
(* .lanes.lock may start out its, with or without its pid (InitLock).     *)
(* Time is not modelled: "over 10 minutes old" is a flag that may turn on *)
(* for a dir whose maker is dead or, with Stall, for any dir (a live      *)
(* holder that runs for minutes: check_and reads every open PR, and with  *)
(* --files each PR's files, through gh-budget.sh's pacing). PID reuse is  *)
(* not modelled: the start time compare is device-lock.sh's, checked in   *)
(* models/device-lock. Older copies (no flock, rmdir over 5 min) are not  *)
(* modelled: see models/README.md. With Flock = FALSE the flock always    *)
(* succeeds and excludes nobody: the dir alone (evidence only).           *)
(***************************************************************************)
EXTENDS Integers, FiniteSets

CONSTANTS
  N,          \* number of lane-claim.sh add/set processes
  Deaths,     \* may a process be killed (kill -9, no EXIT trap) at any step?
  Stall,      \* may a live holder's lock grow over 10 minutes old?
  InitLock,   \* .lanes.lock at the start: subset of {"free", "dead_pid", "dead_nopid"}
  Flock,      \* TRUE: the script; FALSE: no flock, the dir alone (evidence only)
  Tomb        \* TRUE: release by tombstone (#531); FALSE: rm -f pid start, then rmdir

Procs == 1..N
Ghost == 0
None  == -1

VARIABLES
  flk,     \* the flock's holder, or None
  dirMk,   \* the maker of the dir at .lanes.lock, or None
  dirPid,  \* the dir has its maker's pid (and start)
  aged,    \* the dir is over 10 minutes old
  alive,   \* per process
  pc,      \* per process
  jd,      \* per process: the owner lock_busy read: [mk, pid]
  broke,   \* ghost: lock_busy removed the dir of a live process
  wedged,  \* ghost: a process exited 4 while no live process held the lock
  half,    \* Tomb = FALSE: the process that removed the pid of the dir at the path, not yet its rmdir, or None
  tombs,   \* Tomb = TRUE: the processes whose tombstone is left
  swept    \* ghost: a sweep removed the tombstone of a live process

vars == <<flk, dirMk, dirPid, aged, alive, pc, jd, broke, wedged, half, tombs, swept>>
New == <<half, tombs, swept>>

NoJd == [mk |-> None, pid |-> FALSE]

Init == /\ flk = None
        /\ \E l \in InitLock :
             /\ dirMk = IF l = "free" THEN None ELSE Ghost
             /\ dirPid = (l = "dead_pid")
        /\ aged = FALSE
        /\ alive = [p \in Procs |-> TRUE]
        /\ pc = [p \in Procs |-> "flock"]
        /\ jd = [p \in Procs |-> NoJd]
        /\ broke = FALSE /\ wedged = FALSE
        /\ half = None /\ tombs = {} /\ swept = FALSE

Go(p, l) == pc' = [pc EXCEPT ![p] = l]
Exit(p)  == Go(p, "done") /\ alive' = [alive EXCEPT ![p] = FALSE]
Live(m)  == m \in Procs /\ alive[m]
\* A process gives up (exit 4): the kernel drops its flock. A wedge when nobody live holds it.
GiveUp(p) == /\ Exit(p)
             /\ flk' = IF flk = p THEN None ELSE flk
             /\ wedged' = (wedged \/ ~((flk # p /\ Live(flk)) \/ Live(dirMk)
                                       \/ (dirMk # None /\ ~dirPid /\ ~aged)))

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
               /\ UNCHANGED <<dirMk, dirPid, aged, jd, broke>>

\* take_dir: mkdir .lanes.lock; failed: lock_busy.
Mkdir(p) == /\ pc[p] = "mkdir"
            /\ IF dirMk = None
                 THEN dirMk' = p /\ dirPid' = FALSE /\ aged' = FALSE /\ Go(p, "own")
                 ELSE UNCHANGED <<dirMk, dirPid, aged>> /\ Go(p, "read")
            /\ UNCHANGED <<flk, alive, jd, broke, wedged>> /\ UNCHANGED New

\* Write start, then pid, into the dir at the path; own_lock reads them back.
Own(p) == /\ pc[p] = "own"
          /\ dirPid' = (dirMk = p \/ dirPid)
          /\ Go(p, "cs")
          /\ UNCHANGED <<flk, dirMk, aged, alive, jd, broke, wedged>> /\ UNCHANGED New

\* lock_busy: [[ -d ]] (gone: mkdir again), then read pid and start.
Read(p) == /\ pc[p] = "read"
           /\ IF dirMk = None
                THEN Go(p, "mkdir") /\ UNCHANGED jd
                ELSE /\ jd' = [jd EXCEPT ![p] = [mk |-> dirMk, pid |-> dirPid]]
                     /\ Go(p, "judge")
           /\ UNCHANGED <<flk, dirMk, dirPid, aged, alive, broke, wedged>> /\ UNCHANGED New

\* A pid whose holder lives, or a pid-less dir under 10 min: busy (next round, or exit 4).
\* Else go on to the re-read. The liveness and the age are read now, after the read.
Judge(p) == /\ pc[p] = "judge"
            /\ LET busy == IF jd[p].pid THEN Live(jd[p].mk) ELSE ~aged
               IN IF busy
                    THEN \/ Go(p, "mkdir") /\ UNCHANGED <<flk, alive, wedged>>
                         \/ GiveUp(p)
                    ELSE Go(p, "reread") /\ UNCHANGED <<flk, alive, wedged>>
            /\ UNCHANGED <<dirMk, dirPid, aged, jd, broke>> /\ UNCHANGED New

\* Re-read pid and start: unchanged goes on to the removal, else busy (mkdir again).
\* The files say only who wrote the pid: two pid-less dirs, or no dir, read the same.
Reread(p) == /\ pc[p] = "reread"
             /\ LET same == IF jd[p].pid THEN dirMk = jd[p].mk /\ dirPid
                                         ELSE dirMk = None \/ ~dirPid
                IN Go(p, IF same THEN "rm" ELSE "mkdir")
             /\ UNCHANGED <<flk, dirMk, dirPid, aged, alive, jd, broke, wedged>> /\ UNCHANGED New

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

\* lock_busy's removal, then mkdir again at once.
Rm(p) == /\ pc[p] = "rm" /\ Rm1(p, "rm2", TRUE)
         /\ UNCHANGED <<flk, alive, jd, wedged>>
Rm2b(p) == /\ pc[p] = "rm2" /\ Rm2(p, "mkdir", TRUE)
           /\ UNCHANGED <<flk, alive, jd, wedged>>

\* The command (check_and append, or set_status) ends, by exit or return.
Leave(p) == /\ pc[p] = "cs" /\ Go(p, "unrm")
            /\ UNCHANGED <<flk, dirMk, dirPid, aged, alive, jd, broke, wedged>> /\ UNCHANGED New

\* unlock: remove the dir while its pid and start are this run's own.
UnRm(p) == /\ pc[p] = "unrm"
           /\ IF dirMk = p /\ dirPid
                THEN Rm1(p, "unrm2", FALSE)
                ELSE Go(p, "unfl") /\ UNCHANGED <<dirMk, dirPid, aged, broke>> /\ UNCHANGED New
           /\ UNCHANGED <<flk, alive, jd, wedged>>
UnRm2(p) == /\ pc[p] = "unrm2" /\ Rm2(p, "unfl", FALSE)
            /\ UNCHANGED <<flk, alive, jd, wedged>>

\* exec 9>&-: the kernel drops the flock; the run ends.
UnFl(p) == /\ pc[p] = "unfl"
           /\ flk' = IF flk = p THEN None ELSE flk
           /\ Exit(p)
           /\ UNCHANGED <<dirMk, dirPid, aged, jd, broke, wedged>> /\ UNCHANGED New

\* kill -9: no trap; the kernel drops its flock (no child keeps fd 9), its dir and its tombstone stay.
Die(p) == /\ Deaths /\ pc[p] \notin {"done", "dead"}
          /\ Go(p, "dead") /\ alive' = [alive EXCEPT ![p] = FALSE]
          /\ flk' = IF flk = p THEN None ELSE flk
          /\ UNCHANGED <<dirMk, dirPid, aged, jd, broke, wedged>> /\ UNCHANGED New

\* The dir at the path grows over 10 minutes old: a dead maker's, or with Stall any.
Age == /\ dirMk # None /\ ~aged /\ (Stall \/ ~Live(dirMk))
       /\ aged' = TRUE
       /\ UNCHANGED <<flk, dirMk, dirPid, alive, pc, jd, broke, wedged>> /\ UNCHANGED New

Next == \/ Age
        \/ \E p \in Procs : \/ FlockTry(p) \/ Mkdir(p) \/ Own(p) \/ Read(p) \/ Judge(p)
                            \/ Reread(p) \/ Rm(p) \/ Rm2b(p) \/ Leave(p) \/ UnRm(p) \/ UnRm2(p)
                            \/ UnFl(p) \/ Die(p)

Spec == Init /\ [][Next]_vars

TypeOK == /\ flk \in Procs \cup {None}
          /\ dirMk \in Procs \cup {Ghost, None}
          /\ dirPid \in BOOLEAN /\ aged \in BOOLEAN
          /\ alive \in [Procs -> BOOLEAN]
          /\ pc \in [Procs -> {"flock", "mkdir", "own", "read", "judge", "reread", "rm", "rm2",
                               "cs", "unrm", "unrm2", "unfl", "done", "dead"}]
          /\ broke \in BOOLEAN /\ wedged \in BOOLEAN
          /\ half \in Procs \cup {None} /\ tombs \subseteq Procs /\ swept \in BOOLEAN

\* ---- properties --------------------------------------------------------------
\* At most one process runs the locked command (two adds both passing the
\* duplicate check, or an append lost to set_status's rewrite).
MutualExclusion == Cardinality({p \in Procs : pc[p] = "cs"}) <= 1

\* A break removes only a dead holder's dir: never a live one's (the double break and the
\* stall of #520).
NoLiveBreak == ~broke

\* Bounded proxy for "a lock left by a dead holder is freed": a run gives up (exit 4) only while a
\* live process holds the flock or the dir, or the dir is pid-less and under 10 minutes old.
DeadHolderReclaimable == ~wedged

\* #531: a removal cut in half by a kill never leaves the dir at the path. A pid-less dir there
\* whose remover is dead is waited on by every run, exit 4, until it is 10 minutes old (which
\* DeadHolderReclaimable allows, as it must for a run killed before its pid write).
NoStrandedLock == half = None \/ Live(half)

\* A sweep removes only the tombstone of a dead run, never one a live run is still removing.
NoLiveSweep == ~swept

Alias == [ pc    |-> pc,
           flock |-> IF flk = None THEN "free" ELSE <<"held by", flk>>,
           lock  |-> IF dirMk = None THEN "absent"
                     ELSE <<"dir of", dirMk, IF dirPid THEN "pid" ELSE "no pid",
                            IF aged THEN "old" ELSE "new">>,
           tombs |-> tombs,
           alive |-> alive ]
=============================================================================
