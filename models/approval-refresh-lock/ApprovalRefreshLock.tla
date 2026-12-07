------------------------- MODULE ApprovalRefreshLock -------------------------
(***************************************************************************)
(* The lock of skills/orchestrate/scripts/approval-refresh.sh (take_lock   *)
(* and cleanup): <git-dir>/approval-refresh.lock, a directory with a pid  *)
(* file.                                                                   *)
(*                                                                         *)
(* take_lock, up to 3 rounds:                                              *)
(*   mkdir lock; on success write $$ to lock/pid (set -e: a failed write   *)
(*   ends the run) and hold it.                                            *)
(*   Else read lock/pid up to 5 times, 0.2 s apart, until non-empty.       *)
(*   If that pid is alive (kill -0), fail. Else mv lock to a unique        *)
(*   tombstone; if the tombstone's pid equals the pid read, remove it,     *)
(*   else mv it back to lock (onto an existing lock dir, mv puts it        *)
(*   inside that dir).                                                     *)
(* cleanup (EXIT trap): if lock/pid is $$, rm -f lock/pid; rmdir lock.     *)
(*                                                                         *)
(* One step = one file-system operation or one test of a value read       *)
(* earlier. Paths are what the script names: lock/pid is whatever dir is   *)
(* at the lock path at that moment. A dir is named by the process that     *)
(* made it (each run makes at most one); Ghost is a holder that died       *)
(* before the model starts. Time is not modelled except the 5 reads, which *)
(* span 0.8 s: with PidStall = FALSE they end empty only when the first   *)
(* and the last read saw the same thing with no stall needed: a pid-less   *)
(* dir left by a dead maker, or no lock dir at all while no other run is   *)
(* about to mkdir (Hurrying). With TRUE any empty streak may end           *)
(* them, which adds a live maker stalled 0.8 s before its pid write.       *)
(* The tombstone's rm -f pid; rmdir is one step: nobody else writes into   *)
(* a tombstone, so a death between the two only leaves an empty dir aside.*)
(***************************************************************************)
EXTENDS Integers, FiniteSets

CONSTANTS
  N,         \* number of approval-refresh.sh runs on one worktree (3)
  PidReuse,  \* may a dead process's PID be taken by an unrelated process?
  PidStall,  \* may any empty streak of reads end the loop (see above)?
  Deaths,    \* may a run be killed (kill -9, no EXIT trap) at any step?
  GhostLock  \* how the lock may start out: a subset of {"absent", "pid", "empty"}:
             \* free, or left by a dead run after (or before) it wrote its pid

Procs == 1..N
Ghost == 0
Pids  == {Ghost} \cup Procs
None  == -1
Unset == -2
Tries == 3

VARIABLES
  lockAt,  \* the dir at the lock path (by maker), or None
  dpid,    \* per dir: its pid file, or None (absent or empty)
  kids,    \* per dir: a tombstone was moved inside it, so rmdir fails
  tomb,    \* per process: the dir in its tombstone, or None
  alive, reused,   \* per PID
  pc, try,         \* per process: where it is, which take_lock round
  rd,      \* per process: the pid it read from lock/pid
  seen     \* per process: the dir at the first of its current empty reads

vars == <<lockAt, dpid, kids, tomb, alive, reused, pc, try, rd, seen>>

Init ==
  /\ \E g \in GhostLock :
       /\ lockAt = IF g = "absent" THEN None ELSE Ghost
       /\ dpid = [d \in Pids |-> IF d = Ghost /\ g = "pid" THEN Ghost ELSE None]
  /\ kids = [d \in Pids |-> FALSE]
  /\ tomb = [p \in Procs |-> None]
  /\ alive = [x \in Pids |-> x # Ghost]
  /\ reused = [x \in Pids |-> FALSE]
  /\ pc = [p \in Procs |-> "mk"]
  /\ try = [p \in Procs |-> 1]
  /\ rd = [p \in Procs |-> None]
  /\ seen = [p \in Procs |-> Unset]

Go(p, l) == pc' = [pc EXCEPT ![p] = l]
\* exit 1 (fail) or the end of cleanup: the process is gone.
Exit(p)  == /\ pc' = [pc EXCEPT ![p] = "done"]
            /\ alive' = [alive EXCEPT ![p] = FALSE]
KeepFs   == UNCHANGED <<lockAt, dpid, kids, tomb>>
\* The end of a take_lock round: the next round, or fail after the third.
NextRound(p) == IF try[p] < Tries
                  THEN Go(p, "mk") /\ try' = [try EXCEPT ![p] = try[p] + 1] /\ UNCHANGED alive
                  ELSE Exit(p) /\ UNCHANGED try

\* ---- take_lock ------------------------------------------------------------
Mk(p) == /\ pc[p] = "mk"
         /\ IF lockAt = None
              THEN /\ lockAt' = p /\ dpid' = [dpid EXCEPT ![p] = None] /\ Go(p, "wpid")
              ELSE /\ Go(p, "rd") /\ UNCHANGED <<lockAt, dpid>>
         /\ seen' = [seen EXCEPT ![p] = Unset]
         /\ UNCHANGED <<kids, tomb, alive, reused, try, rd>>

\* printf $$ > lock/pid: lands in whatever dir is there; with none, set -e exits
\* (cleanup does nothing: lockdir is not set yet).
WPid(p) == /\ pc[p] = "wpid"
           /\ IF lockAt # None
                THEN /\ dpid' = [dpid EXCEPT ![lockAt] = p] /\ Go(p, "cs") /\ UNCHANGED alive
                ELSE /\ Exit(p) /\ UNCHANGED dpid
           /\ UNCHANGED <<lockAt, kids, tomb, reused, try, rd, seen>>

\* pid=$(head -n 1 lock/pid): non-empty ends the loop; empty, read again or
\* (after the fifth read) go on with an empty pid.
\* A run that will mkdir within milliseconds, so the path cannot stay free for
\* 0.8 s while it lives: one past its first failed round, or between its
\* verdict and its next mkdir. (A run not yet started, or one in its own
\* reads, may well leave the path alone that long.)
Hurrying(q) == \/ pc[q] \in {"judge", "mv", "tcmp", "trm", "back"}
               \/ pc[q] = "mk" /\ try[q] > 1
GiveUpOK(p, s) ==
  \/ PidStall
  \/ lockAt = None /\ s = None /\ ~\E q \in Procs \ {p} : Hurrying(q)
  \/ lockAt # None /\ lockAt = s /\ dpid[lockAt] = None /\ ~alive[lockAt]
Rd(p) == /\ pc[p] = "rd"
         /\ LET v == IF lockAt = None THEN None ELSE dpid[lockAt]
                s == IF seen[p] = Unset THEN lockAt ELSE seen[p]
            IN /\ rd' = [rd EXCEPT ![p] = v]
               /\ IF v # None
                    THEN Go(p, "judge") /\ seen' = [seen EXCEPT ![p] = Unset]
                    ELSE /\ seen' = [seen EXCEPT ![p] = s]
                         /\ \/ UNCHANGED pc
                            \/ GiveUpOK(p, s) /\ Go(p, "judge")
         /\ KeepFs /\ UNCHANGED <<alive, reused, try>>

\* [[ $pid =~ ^[0-9]+$ ]] && kill -0 $pid: a live (or reused) PID makes it fail.
Judge(p) == /\ pc[p] = "judge"
            /\ IF rd[p] \in Pids /\ (alive[rd[p]] \/ reused[rd[p]])
                 THEN Exit(p)
                 ELSE Go(p, "mv") /\ UNCHANGED alive
            /\ KeepFs /\ UNCHANGED <<reused, try, rd, seen>>

\* mv lock tomb: atomic; moves whatever dir is there now.
Mv(p) == /\ pc[p] = "mv"
         /\ IF lockAt # None
              THEN /\ tomb' = [tomb EXCEPT ![p] = lockAt] /\ lockAt' = None
                   /\ Go(p, "tcmp") /\ UNCHANGED <<alive, try>>
              ELSE NextRound(p) /\ UNCHANGED <<tomb, lockAt>>
         /\ UNCHANGED <<dpid, kids, reused, rd, seen>>

\* [[ $(head -n 1 tomb/pid) == $pid ]]
TCmp(p) == /\ pc[p] = "tcmp"
           /\ Go(p, IF dpid[tomb[p]] = rd[p] THEN "trm" ELSE "back")
           /\ KeepFs /\ UNCHANGED <<alive, reused, try, rd, seen>>

\* rm -f tomb/pid; rmdir tomb || true: the dir leaves play either way.
TRm(p) == /\ pc[p] = "trm"
          /\ tomb' = [tomb EXCEPT ![p] = None]
          /\ NextRound(p)
          /\ UNCHANGED <<lockAt, dpid, kids, reused, rd, seen>>

\* mv tomb lock || true: back in place, or into a lock dir made meanwhile.
Back(p) == /\ pc[p] = "back"
           /\ IF lockAt = None
                THEN lockAt' = tomb[p] /\ UNCHANGED kids
                ELSE kids' = [kids EXCEPT ![lockAt] = TRUE] /\ UNCHANGED lockAt
           /\ tomb' = [tomb EXCEPT ![p] = None]
           /\ NextRound(p)
           /\ UNCHANGED <<dpid, reused, rd, seen>>

\* ---- the run, then cleanup (EXIT trap) ----------------------------------------
Leave(p) == /\ pc[p] = "cs" /\ Go(p, "rel_rd")
            /\ KeepFs /\ UNCHANGED <<alive, reused, try, rd, seen>>
\* [[ $(cat lock/pid) == $$ ]]
RelRd(p) == /\ pc[p] = "rel_rd"
            /\ IF lockAt # None /\ dpid[lockAt] = p THEN Go(p, "rel_rm") /\ UNCHANGED alive
                                                    ELSE Exit(p)
            /\ KeepFs /\ UNCHANGED <<reused, try, rd, seen>>
\* rm -f lock/pid
RelRm(p) == /\ pc[p] = "rel_rm"
            /\ IF lockAt # None THEN dpid' = [dpid EXCEPT ![lockAt] = None] ELSE UNCHANGED dpid
            /\ Go(p, "rel_rmdir")
            /\ UNCHANGED <<lockAt, kids, tomb, alive, reused, try, rd, seen>>
\* rmdir lock || true: fails on a dir with a pid file or a tombstone inside.
RelRmdir(p) == /\ pc[p] = "rel_rmdir"
               /\ IF lockAt # None /\ dpid[lockAt] = None /\ ~kids[lockAt]
                    THEN lockAt' = None ELSE UNCHANGED lockAt
               /\ Exit(p)
               /\ UNCHANGED <<dpid, kids, tomb, reused, try, rd, seen>>

\* ---- the environment -------------------------------------------------------
Die(p) == /\ Deaths /\ pc[p] \notin {"done", "dead"}
          /\ pc' = [pc EXCEPT ![p] = "dead"] /\ alive' = [alive EXCEPT ![p] = FALSE]
          /\ KeepFs /\ UNCHANGED <<reused, try, rd, seen>>
ReusePid(x) == /\ PidReuse /\ ~alive[x] /\ ~reused[x]
               /\ reused' = [reused EXCEPT ![x] = TRUE]
               /\ KeepFs /\ UNCHANGED <<alive, pc, try, rd, seen>>

Next == \/ \E p \in Procs : \/ Mk(p) \/ WPid(p) \/ Rd(p) \/ Judge(p) \/ Mv(p)
                            \/ TCmp(p) \/ TRm(p) \/ Back(p)
                            \/ Leave(p) \/ RelRd(p) \/ RelRm(p) \/ RelRmdir(p) \/ Die(p)
        \/ \E x \in Pids : ReusePid(x)

Spec == Init /\ [][Next]_vars

TypeOK == /\ lockAt \in Pids \cup {None}
          /\ dpid \in [Pids -> Pids \cup {None}]
          /\ tomb \in [Procs -> Pids \cup {None}]

\* ---- properties --------------------------------------------------------------
\* At most one run between take_lock returning and its cleanup.
MutualExclusion == Cardinality({p \in Procs : pc[p] = "cs"}) <= 1

\* Bounded proxy for "a dead holder's lock is eventually reclaimable": a lock
\* whose pid file names a dead process fails kill -0 (an empty pid file is
\* always reclaimed). kill -0 is the whole liveness test here, so this only
\* restates that a reused PID passes it: the point of _pidreuse is the
\* consequence, every run fails until the unrelated process exits.
DeadHolderReclaimable ==
  (lockAt # None /\ dpid[lockAt] # None /\ ~alive[dpid[lockAt]]) => ~reused[dpid[lockAt]]

\* A short trace view (ALIAS in the .cfg).
Show(x) == IF x = None THEN "-" ELSE x
Alias == [ pc    |-> pc,
           lock  |-> IF lockAt = None THEN "absent"
                     ELSE <<"dir of", lockAt, "pid", Show(dpid[lockAt])>>,
           tomb  |-> [p \in Procs |-> Show(tomb[p])],
           read  |-> [p \in Procs |-> Show(rd[p])],
           alive |-> [p \in Procs |-> alive[p]] ]
=============================================================================
