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
(*   re-read pid and start and, only if they are unchanged, remove them   *)
(*   and rmdir, then mkdir again at once. A busy round may be the last:    *)
(*   exit 4. Then write start, then pid, check them (own_lock) and run the *)
(*   command (check_and append, or set_status).                            *)
(* unlock (EXIT trap): remove pid, start and the dir while pid and start   *)
(*   are this run's own; close fd 9 (the kernel drops the flock, as it     *)
(*   does when the run dies). The command's children run with fd 9 closed, *)
(*   so none keeps the flock after the run ends (the question of           *)
(*   models/mkdir-lock FlockLock_inherit_orphan.cfg; not modelled here).   *)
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
  Flock       \* TRUE: the script; FALSE: no flock, the dir alone (evidence only)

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
  wedged   \* ghost: a process exited 4 while no live process held the lock

vars == <<flk, dirMk, dirPid, aged, alive, pc, jd, broke, wedged>>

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

Go(p, l) == pc' = [pc EXCEPT ![p] = l]
Exit(p)  == Go(p, "done") /\ alive' = [alive EXCEPT ![p] = FALSE]
Live(m)  == m \in Procs /\ alive[m]
\* A process gives up (exit 4): the kernel drops its flock. A wedge when nobody live holds it.
GiveUp(p) == /\ Exit(p)
             /\ flk' = IF flk = p THEN None ELSE flk
             /\ wedged' = (wedged \/ ~((flk # p /\ Live(flk)) \/ Live(dirMk)
                                       \/ (dirMk # None /\ ~dirPid /\ ~aged)))

\* flock_try: take the flock if nobody has it; else sleep and retry, or give up.
FlockTry(p) == /\ pc[p] = "flock"
               /\ IF ~Flock \/ flk = None
                    THEN /\ flk' = IF Flock THEN p ELSE flk
                         /\ Go(p, "mkdir") /\ UNCHANGED <<alive, wedged>>
                    ELSE \/ UNCHANGED <<flk, pc, alive, wedged>>
                         \/ GiveUp(p)
               /\ UNCHANGED <<dirMk, dirPid, aged, jd, broke>>

\* take_dir: mkdir .lanes.lock; failed: lock_busy.
Mkdir(p) == /\ pc[p] = "mkdir"
            /\ IF dirMk = None
                 THEN dirMk' = p /\ dirPid' = FALSE /\ aged' = FALSE /\ Go(p, "own")
                 ELSE UNCHANGED <<dirMk, dirPid, aged>> /\ Go(p, "read")
            /\ UNCHANGED <<flk, alive, jd, broke, wedged>>

\* Write start, then pid, into the dir at the path; own_lock reads them back.
Own(p) == /\ pc[p] = "own"
          /\ dirPid' = (dirMk = p \/ dirPid)
          /\ Go(p, "cs")
          /\ UNCHANGED <<flk, dirMk, aged, alive, jd, broke, wedged>>

\* lock_busy: [[ -d ]] (gone: mkdir again), then read pid and start.
Read(p) == /\ pc[p] = "read"
           /\ IF dirMk = None
                THEN Go(p, "mkdir") /\ UNCHANGED jd
                ELSE /\ jd' = [jd EXCEPT ![p] = [mk |-> dirMk, pid |-> dirPid]]
                     /\ Go(p, "judge")
           /\ UNCHANGED <<flk, dirMk, dirPid, aged, alive, broke, wedged>>

\* A pid whose holder lives, or a pid-less dir under 10 min: busy (next round, or exit 4).
\* Else go on to the re-read. The liveness and the age are read now, after the read.
Judge(p) == /\ pc[p] = "judge"
            /\ LET busy == IF jd[p].pid THEN Live(jd[p].mk) ELSE ~aged
               IN IF busy
                    THEN \/ Go(p, "mkdir") /\ UNCHANGED <<flk, alive, wedged>>
                         \/ GiveUp(p)
                    ELSE Go(p, "reread") /\ UNCHANGED <<flk, alive, wedged>>
            /\ UNCHANGED <<dirMk, dirPid, aged, jd, broke>>

\* Re-read pid and start: unchanged goes on to the removal, else busy (mkdir again).
\* The files say only who wrote the pid: two pid-less dirs, or no dir, read the same.
Reread(p) == /\ pc[p] = "reread"
             /\ LET same == IF jd[p].pid THEN dirMk = jd[p].mk /\ dirPid
                                         ELSE dirMk = None \/ ~dirPid
                IN Go(p, IF same THEN "rm" ELSE "mkdir")
             /\ UNCHANGED <<flk, dirMk, dirPid, aged, alive, jd, broke, wedged>>

\* rm -f pid start; rmdir: whatever dir is at the path now; then mkdir again at once.
Rm(p) == /\ pc[p] = "rm"
         /\ broke' = (broke \/ Live(dirMk))
         /\ dirMk' = None /\ dirPid' = FALSE /\ aged' = FALSE
         /\ Go(p, "mkdir")
         /\ UNCHANGED <<flk, alive, jd, wedged>>

\* The command (check_and append, or set_status) ends, by exit or return.
Leave(p) == /\ pc[p] = "cs" /\ Go(p, "unrm")
            /\ UNCHANGED <<flk, dirMk, dirPid, aged, alive, jd, broke, wedged>>

\* unlock: remove the dir while its pid and start are this run's own.
UnRm(p) == /\ pc[p] = "unrm"
           /\ IF dirMk = p /\ dirPid
                THEN dirMk' = None /\ dirPid' = FALSE /\ aged' = FALSE
                ELSE UNCHANGED <<dirMk, dirPid, aged>>
           /\ Go(p, "unfl")
           /\ UNCHANGED <<flk, alive, jd, broke, wedged>>

\* exec 9>&-: the kernel drops the flock; the run ends.
UnFl(p) == /\ pc[p] = "unfl"
           /\ flk' = IF flk = p THEN None ELSE flk
           /\ Exit(p)
           /\ UNCHANGED <<dirMk, dirPid, aged, jd, broke, wedged>>

\* kill -9: no trap; the kernel drops its flock (no child keeps fd 9), its dir stays.
Die(p) == /\ Deaths /\ pc[p] \notin {"done", "dead"}
          /\ Go(p, "dead") /\ alive' = [alive EXCEPT ![p] = FALSE]
          /\ flk' = IF flk = p THEN None ELSE flk
          /\ UNCHANGED <<dirMk, dirPid, aged, jd, broke, wedged>>

\* The dir at the path grows over 10 minutes old: a dead maker's, or with Stall any.
Age == /\ dirMk # None /\ ~aged /\ (Stall \/ ~Live(dirMk))
       /\ aged' = TRUE
       /\ UNCHANGED <<flk, dirMk, dirPid, alive, pc, jd, broke, wedged>>

Next == \/ Age
        \/ \E p \in Procs : \/ FlockTry(p) \/ Mkdir(p) \/ Own(p) \/ Read(p) \/ Judge(p)
                            \/ Reread(p) \/ Rm(p) \/ Leave(p) \/ UnRm(p) \/ UnFl(p) \/ Die(p)

Spec == Init /\ [][Next]_vars

TypeOK == /\ flk \in Procs \cup {None}
          /\ dirMk \in Procs \cup {Ghost, None}
          /\ dirPid \in BOOLEAN /\ aged \in BOOLEAN
          /\ alive \in [Procs -> BOOLEAN]
          /\ pc \in [Procs -> {"flock", "mkdir", "own", "read", "judge", "reread", "rm",
                               "cs", "unrm", "unfl", "done", "dead"}]
          /\ broke \in BOOLEAN /\ wedged \in BOOLEAN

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

Alias == [ pc    |-> pc,
           flock |-> IF flk = None THEN "free" ELSE <<"held by", flk>>,
           lock  |-> IF dirMk = None THEN "absent"
                     ELSE <<"dir of", dirMk, IF dirPid THEN "pid" ELSE "no pid",
                            IF aged THEN "old" ELSE "new">>,
           alive |-> alive ]
=============================================================================
