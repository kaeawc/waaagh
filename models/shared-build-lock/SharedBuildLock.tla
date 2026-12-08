--------------------------- MODULE SharedBuildLock ---------------------------
(***************************************************************************)
(* The build lock of skills/orchestrate/scripts/shared-build.sh, after    *)
(* #523: <build root>/shared/<key>.flock, a kernel flock on fd 9, and,     *)
(* held under it, <key>.lock, a directory with an owner file (pid, start  *)
(* time, lane) written by one printf. Both are held for the whole build;  *)
(* the build command runs with fd 9 closed.                                *)
(*                                                                         *)
(* The wait loop: lock_take; on failure nap and try again, or at the      *)
(* --wait deadline exit 75. lock_take:                                     *)
(*   try the flock (non-blocking); once held, keep it across rounds.       *)
(*   take_dir: mkdir <key>.lock; if that fails, lock_busy judges the dir:  *)
(*   read pid and start; a pid whose process is alive (same start time)   *)
(*   is busy, a pid-less dir is busy until it is over 1 minute old; else   *)
(*   re-read pid and start and, only if they are unchanged, remove the     *)
(*   owner file and rmdir, then mkdir again at once. Then write the owner  *)
(*   file, check it (own_lock), and build.                                 *)
(* lock_release (after the build, and in the EXIT trap): remove the owner *)
(*   file and the dir while pid and start are this run's own; close fd 9  *)
(*   (the kernel drops the flock, as it does when the run dies). The      *)
(*   build command runs with fd 9 closed, so a build left running by a    *)
(*   killed lane never keeps the flock (the question of models/mkdir-lock *)
(*   FlockLock_inherit_orphan.cfg; tested in shared-build.bats, not       *)
(*   modelled here).                                                       *)
(*                                                                         *)
(* One step = one file-system operation or one test of a value read       *)
(* earlier. A dir is named by the process that made it (each makes at     *)
(* most one); Ghost (0) is a run that died before the model starts:       *)
(* <key>.lock may start out its, with or without its pid (InitLock). The  *)
(* finished-build check (reuse, at the top of each round and again under  *)
(* the lock) only ends a run early, and a build may fail and leave no     *)
(* marker: it is left out. Time is not modelled: "over 1 minute old" is a *)
(* flag that may turn on for a dir whose maker is dead or, with Stall,    *)
(* for any dir. PID reuse is not modelled: the start time compare is      *)
(* device-lock.sh's, checked in models/device-lock. Older copies (no      *)
(* flock) are not modelled: see models/README.md. With Flock = FALSE the  *)
(* flock always succeeds and excludes nobody: the dir alone (evidence).   *)
(***************************************************************************)
EXTENDS Integers, FiniteSets

CONSTANTS
  N,          \* number of shared-build.sh processes on one key
  Deaths,     \* may a process be killed (kill -9, no EXIT trap) at any step?
  Stall,      \* may a live holder's pid-less dir grow over 1 minute old?
  InitLock,   \* <key>.lock at the start: subset of {"free", "dead_pid", "dead_nopid"}
  Flock       \* TRUE: the script; FALSE: no flock, the dir alone (evidence only)

Procs == 1..N
Ghost == 0
None  == -1

VARIABLES
  flk,     \* the flock's holder, or None
  dirMk,   \* the maker of the dir at <key>.lock, or None
  dirPid,  \* the dir has its maker's owner file (pid and start)
  aged,    \* the dir is over 1 minute old
  alive,   \* per process
  pc,      \* per process
  jd,      \* per process: the owner lock_busy read: [mk, pid]
  broke,   \* ghost: lock_busy removed the dir of a live process
  wedged   \* ghost: a process exited 75 while no live process held the lock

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
\* A process reaches its --wait deadline (exit 75): the kernel drops its flock. A wedge when
\* nobody live holds the lock.
GiveUp(p) == /\ Exit(p)
             /\ flk' = IF flk = p THEN None ELSE flk
             /\ wedged' = (wedged \/ ~((flk # p /\ Live(flk)) \/ Live(dirMk)
                                       \/ (dirMk # None /\ ~dirPid /\ ~aged)))

\* flock_try: take the flock if nobody has it; else nap and retry, or give up.
FlockTry(p) == /\ pc[p] = "flock"
               /\ IF ~Flock \/ flk = None
                    THEN /\ flk' = IF Flock THEN p ELSE flk
                         /\ Go(p, "mkdir") /\ UNCHANGED <<alive, wedged>>
                    ELSE \/ UNCHANGED <<flk, pc, alive, wedged>>
                         \/ GiveUp(p)
               /\ UNCHANGED <<dirMk, dirPid, aged, jd, broke>>

\* take_dir: mkdir <key>.lock; failed: lock_busy.
Mkdir(p) == /\ pc[p] = "mkdir"
            /\ IF dirMk = None
                 THEN dirMk' = p /\ dirPid' = FALSE /\ aged' = FALSE /\ Go(p, "own")
                 ELSE UNCHANGED <<dirMk, dirPid, aged>> /\ Go(p, "read")
            /\ UNCHANGED <<flk, alive, jd, broke, wedged>>

\* printf pid, start, lane > <key>.lock/owner (into the dir at the path); own_lock reads it back.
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

\* A pid whose holder lives, or a pid-less dir under 1 min: busy (nap and retry, or exit 75).
\* Else go on to the re-read. The liveness and the age are read now, after the read.
Judge(p) == /\ pc[p] = "judge"
            /\ LET busy == IF jd[p].pid THEN Live(jd[p].mk) ELSE ~aged
               IN IF busy
                    THEN \/ Go(p, "mkdir") /\ UNCHANGED <<flk, alive, wedged>>
                         \/ GiveUp(p)
                    ELSE Go(p, "reread") /\ UNCHANGED <<flk, alive, wedged>>
            /\ UNCHANGED <<dirMk, dirPid, aged, jd, broke>>

\* Re-read pid and start: unchanged goes on to the removal, else busy (mkdir again).
\* The file says only who wrote the pid: two pid-less dirs, or no dir, read the same.
Reread(p) == /\ pc[p] = "reread"
             /\ LET same == IF jd[p].pid THEN dirMk = jd[p].mk /\ dirPid
                                         ELSE dirMk = None \/ ~dirPid
                IN Go(p, IF same THEN "rm" ELSE "mkdir")
             /\ UNCHANGED <<flk, dirMk, dirPid, aged, alive, jd, broke, wedged>>

\* rm -f owner; rmdir: whatever dir is at the path now; then mkdir again at once.
Rm(p) == /\ pc[p] = "rm"
         /\ broke' = (broke \/ Live(dirMk))
         /\ dirMk' = None /\ dirPid' = FALSE /\ aged' = FALSE
         /\ Go(p, "mkdir")
         /\ UNCHANGED <<flk, alive, jd, wedged>>

\* The build (with fd 9 closed) ends, by success or failure.
Build(p) == /\ pc[p] = "cs" /\ Go(p, "unrm")
            /\ UNCHANGED <<flk, dirMk, dirPid, aged, alive, jd, broke, wedged>>

\* lock_release: remove the dir while its pid and start are this run's own.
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

\* kill -9: no trap; the kernel drops its flock (the build does not keep fd 9), its dir stays.
Die(p) == /\ Deaths /\ pc[p] \notin {"done", "dead"}
          /\ Go(p, "dead") /\ alive' = [alive EXCEPT ![p] = FALSE]
          /\ flk' = IF flk = p THEN None ELSE flk
          /\ UNCHANGED <<dirMk, dirPid, aged, jd, broke, wedged>>

\* The dir at the path grows over 1 minute old: a dead maker's, or with Stall any.
Age == /\ dirMk # None /\ ~aged /\ (Stall \/ ~Live(dirMk))
       /\ aged' = TRUE
       /\ UNCHANGED <<flk, dirMk, dirPid, alive, pc, jd, broke, wedged>>

Next == \/ Age
        \/ \E p \in Procs : \/ FlockTry(p) \/ Mkdir(p) \/ Own(p) \/ Read(p) \/ Judge(p)
                            \/ Reread(p) \/ Rm(p) \/ Build(p) \/ UnRm(p) \/ UnFl(p) \/ Die(p)

Spec == Init /\ [][Next]_vars

TypeOK == /\ flk \in Procs \cup {None}
          /\ dirMk \in Procs \cup {Ghost, None}
          /\ dirPid \in BOOLEAN /\ aged \in BOOLEAN
          /\ alive \in [Procs -> BOOLEAN]
          /\ pc \in [Procs -> {"flock", "mkdir", "own", "read", "judge", "reread", "rm",
                               "cs", "unrm", "unfl", "done", "dead"}]
          /\ broke \in BOOLEAN /\ wedged \in BOOLEAN

\* ---- properties --------------------------------------------------------------
\* At most one process builds the key (between lock_take returning 0 and its lock_release).
MutualExclusion == Cardinality({p \in Procs : pc[p] = "cs"}) <= 1

\* A break removes only a dead holder's dir: never a live one's (races A and B of #523).
NoLiveBreak == ~broke

\* Bounded proxy for "a lock left by a dead holder is freed": a run gives up (exit 75) only while a
\* live process holds the flock or the dir, or the dir is pid-less and under 1 minute old.
DeadHolderReclaimable == ~wedged

Alias == [ pc    |-> pc,
           flock |-> IF flk = None THEN "free" ELSE <<"held by", flk>>,
           lock  |-> IF dirMk = None THEN "absent"
                     ELSE <<"dir of", dirMk, IF dirPid THEN "pid" ELSE "no pid",
                            IF aged THEN "old" ELSE "new">>,
           alive |-> alive ]
=============================================================================
