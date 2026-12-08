------------------------------ MODULE HoldLock ------------------------------
(***************************************************************************)
(* The lock of skills/orchestrate/scripts/hold.sh and the hold file it     *)
(* guards: <state dir>/holds.lock, an empty directory, and                 *)
(* <state dir>/holds, rewritten whole (tmp file, then mv) by `add` and by  *)
(* the release of `release` and `check --release`.                         *)
(*                                                                         *)
(* lock: up to 50 rounds 0.1 s apart, mkdir holds.lock; on success set the *)
(*   EXIT trap `rmdir holds.lock`; after the last round exit 4. Nothing    *)
(*   ever breaks the lock.                                                 *)
(* add: lock; rewrite the file with the PR's new line (replacing its old   *)
(*   one); log; exit (trap).                                               *)
(* check --release: rows=$(parsed) BEFORE the lock (an empty list exits 0);*)
(*   lock; for each row evaluate the release condition read in rows; if it *)
(*   is met, release_one: re-read the PR's row (none: exit 3), rewrite the *)
(*   file without it, log; exit (trap).                                    *)
(*                                                                         *)
(* One PR. Its hold is "none", "met" (a condition check would find met,    *)
(* e.g. main-green with no MAIN_RED) or "unmet" (e.g. owner). A process    *)
(* is an `add` of a met or of an unmet hold, or a `check --release`        *)
(* (Roles). The rewrite is one step (mv is atomic). The evaluation of a    *)
(* condition reads GitHub or the state dir; here it is decided by the row  *)
(* read, which is what the script evaluates.                               *)
(***************************************************************************)
EXTENDS Integers, FiniteSets

CONSTANTS
  N,          \* number of hold.sh processes
  Roles,      \* the roles a process may have: subset of {"add_met", "add_unmet", "check"}
  InitHolds,  \* the hold at the start: subset of {"none", "met", "unmet"}
  Deaths      \* may a process be killed (kill -9, no EXIT trap) at any step?

Procs == 1..N
None  == -1

VARIABLES
  lockAt,  \* the dir at the lock path (by maker), or None
  hold,    \* the PR's hold in the hold file
  alive,   \* per process
  pc,      \* per process
  role,    \* per process
  rd,      \* per process: the condition `check` read before the lock
  bad      \* ghost: a release removed a hold whose condition is unmet

vars == <<lockAt, hold, alive, pc, role, rd, bad>>

Init == /\ lockAt = None
        /\ hold \in InitHolds
        /\ alive = [p \in Procs |-> TRUE]
        /\ role \in [Procs -> Roles]
        /\ pc = [p \in Procs |-> IF role[p] = "check" THEN "parse" ELSE "lock"]
        /\ rd = [p \in Procs |-> "none"]
        /\ bad = FALSE

Go(p, l) == pc' = [pc EXCEPT ![p] = l]
Exit(p)  == Go(p, "done") /\ alive' = [alive EXCEPT ![p] = FALSE]

\* rows=$(parsed): read the hold file, unlocked. No row: exit 0.
Parse(p) == /\ pc[p] = "parse"
            /\ rd' = [rd EXCEPT ![p] = hold]
            /\ IF hold = "none" THEN Exit(p) ELSE Go(p, "lock") /\ UNCHANGED alive
            /\ UNCHANGED <<lockAt, hold, role, bad>>

\* mkdir holds.lock; else retry, or exit 4 after the last round.
Lock(p) == /\ pc[p] = "lock"
           /\ IF lockAt = None
                THEN /\ lockAt' = p
                     /\ Go(p, IF role[p] = "check" THEN "eval" ELSE "rewrite")
                     /\ UNCHANGED alive
                ELSE \/ UNCHANGED <<lockAt, pc, alive>>
                     \/ Exit(p) /\ UNCHANGED lockAt
           /\ UNCHANGED <<hold, role, rd, bad>>

\* add: rewrite "$pr" "$line" (mv of the new file), then the log line.
Rewrite(p) == /\ pc[p] = "rewrite"
              /\ hold' = IF role[p] = "add_met" THEN "met" ELSE "unmet"
              /\ Go(p, "rel")
              /\ UNCHANGED <<lockAt, alive, role, rd, bad>>

\* check: the condition of the row read in Parse; met goes to release_one.
Eval(p) == /\ pc[p] = "eval"
           /\ Go(p, IF rd[p] = "met" THEN "relrow" ELSE "rel")
           /\ UNCHANGED <<lockAt, hold, alive, role, rd, bad>>

\* release_one: row=$(held_row "$1"); none: return 3 (set -e ends the run).
RelRow(p) == /\ pc[p] = "relrow"
             /\ Go(p, IF hold = "none" THEN "rel" ELSE "relrm")
             /\ UNCHANGED <<lockAt, hold, alive, role, rd, bad>>

\* rewrite "$1": the file without the PR's line.
RelRm(p) == /\ pc[p] = "relrm"
            /\ bad' = (bad \/ hold = "unmet")
            /\ hold' = "none"
            /\ Go(p, "rel")
            /\ UNCHANGED <<lockAt, alive, role, rd>>

\* EXIT trap: rmdir holds.lock, by path.
Rel(p) == /\ pc[p] = "rel"
          /\ lockAt' = None
          /\ Exit(p)
          /\ UNCHANGED <<hold, role, rd, bad>>

Die(p) == /\ Deaths /\ pc[p] \notin {"done", "dead"}
          /\ Go(p, "dead") /\ alive' = [alive EXCEPT ![p] = FALSE]
          /\ UNCHANGED <<lockAt, hold, role, rd, bad>>

Next == \E p \in Procs : \/ Parse(p) \/ Lock(p) \/ Rewrite(p) \/ Eval(p)
                         \/ RelRow(p) \/ RelRm(p) \/ Rel(p) \/ Die(p)

Spec == Init /\ [][Next]_vars

Holds == {"none", "met", "unmet"}
TypeOK == /\ lockAt \in Procs \cup {None}
          /\ hold \in Holds
          /\ rd \in [Procs -> Holds]
          /\ bad \in BOOLEAN

\* ---- properties --------------------------------------------------------------
Held == {"rewrite", "eval", "relrow", "relrm", "rel"}
\* At most one process between its mkdir and its trap's rmdir.
MutualExclusion == Cardinality({p \in Procs : pc[p] \in Held}) <= 1

\* A release by `check --release` removes only a hold whose condition is met.
ReleasesOnlyMet == ~bad

\* Bounded proxy for "a lock left by a dead holder is eventually freed":
\* nothing in hold.sh removes it, so the lock must never be a dead process's.
DeadHolderReclaimable == lockAt # None => alive[lockAt]

Alias == [ pc    |-> pc,
           role  |-> role,
           lock  |-> IF lockAt = None THEN "absent" ELSE <<"dir of", lockAt>>,
           hold  |-> hold,
           read  |-> rd,
           alive |-> alive ]
=============================================================================
