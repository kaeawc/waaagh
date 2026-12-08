---------------------------- MODULE LaneClaimLock ----------------------------
(***************************************************************************)
(* The lock of skills/orchestrate/scripts/lane-claim.sh (with_lock), which *)
(* serializes `add` (check, then append to lanes.tsv) and `set` (rewrite  *)
(* lanes.tsv): <state dir>/.lanes.lock, an empty directory.                *)
(*                                                                         *)
(* with_lock, up to 300 rounds 0.1 s apart:                                *)
(*   mkdir lock: on success set the EXIT trap `rmdir lock` and run the     *)
(*   command (Mk).                                                         *)
(*   Else: if `find lock -maxdepth 0 -mmin +5` prints the lock (it is      *)
(*   older than 5 minutes) rmdir it (Age, Rmdir); sleep; next round.       *)
(* EXIT trap: rmdir lock, whatever dir is at the path (Rel).               *)
(*                                                                         *)
(* One step = one file-system operation or one test of a value read       *)
(* earlier. A dir is named by the process that made it (each makes at     *)
(* most one); Ghost is a holder that died before the model starts. Time   *)
(* is not modelled: "older than 5 minutes" is a flag that may turn on at  *)
(* any moment for a dir whose maker is dead or, with Stall, for any dir   *)
(* (a live holder that ran over 5 minutes: check_and reads every open PR, *)
(* and with --files each PR's files, through gh-budget.sh's pacing). The  *)
(* 300-round limit (exit 4) only ends a waiter, so it is left out.         *)
(***************************************************************************)
EXTENDS Integers, FiniteSets

CONSTANTS
  N,          \* number of lane-claim.sh add/set processes (3)
  Deaths,     \* may a process be killed (kill -9, no EXIT trap) at any step?
  Stall,      \* may a live holder's lock grow older than 5 minutes?
  GhostLock   \* how the lock may start out: a subset of {"absent", "held"}

Procs == 1..N
Ghost == 0
Pids  == {Ghost} \cup Procs
None  == -1

VARIABLES
  lockAt,  \* the dir at the lock path (by maker), or None
  old,     \* per dir: older than 5 minutes
  alive,   \* per PID
  pc       \* per process

vars == <<lockAt, old, alive, pc>>

Init == /\ \E g \in GhostLock : lockAt = IF g = "absent" THEN None ELSE Ghost
        /\ old = [d \in Pids |-> FALSE]
        /\ alive = [x \in Pids |-> x # Ghost]
        /\ pc = [p \in Procs |-> "mk"]

Go(p, l) == pc' = [pc EXCEPT ![p] = l]

\* mkdir "$lock": on success the trap is set and the command runs.
Mk(p) == /\ pc[p] = "mk"
         /\ IF lockAt = None
              THEN lockAt' = p /\ old' = [old EXCEPT ![p] = FALSE] /\ Go(p, "cs")
              ELSE Go(p, "age") /\ UNCHANGED <<lockAt, old>>
         /\ UNCHANGED alive

\* [[ -z "$(find "$lock" -maxdepth 0 -mmin +5)" ]] || rmdir ...: the find
\* prints nothing when no dir is there.
Age(p) == /\ pc[p] = "age"
          /\ Go(p, IF lockAt # None /\ old[lockAt] THEN "rmdir" ELSE "mk")
          /\ UNCHANGED <<lockAt, old, alive>>

\* rmdir "$lock" || true: removes whatever (empty) dir is there now.
Rmdir(p) == /\ pc[p] = "rmdir"
            /\ lockAt' = None /\ Go(p, "mk")
            /\ UNCHANGED <<old, alive>>

\* The command (check_and append, or set_status) ends, by exit or return.
Leave(p) == /\ pc[p] = "cs" /\ Go(p, "rel")
            /\ UNCHANGED <<lockAt, old, alive>>

\* EXIT trap: rmdir "$lock" 2>/dev/null || true, by path.
Rel(p) == /\ pc[p] = "rel"
          /\ lockAt' = None
          /\ Go(p, "done") /\ alive' = [alive EXCEPT ![p] = FALSE]
          /\ UNCHANGED old

Die(p) == /\ Deaths /\ pc[p] \notin {"done", "dead"}
          /\ Go(p, "dead") /\ alive' = [alive EXCEPT ![p] = FALSE]
          /\ UNCHANGED <<lockAt, old>>

\* The dir at the path grows older than 5 minutes.
GrowOld(d) == /\ lockAt = d /\ ~old[d] /\ (Stall \/ ~alive[d])
              /\ old' = [old EXCEPT ![d] = TRUE]
              /\ UNCHANGED <<lockAt, alive, pc>>

Next == \/ \E p \in Procs : Mk(p) \/ Age(p) \/ Rmdir(p) \/ Leave(p) \/ Rel(p) \/ Die(p)
        \/ \E d \in Pids : GrowOld(d)

Spec == Init /\ [][Next]_vars

TypeOK == /\ lockAt \in Pids \cup {None}
          /\ old \in [Pids -> BOOLEAN]
          /\ alive \in [Pids -> BOOLEAN]
          /\ pc \in [Procs -> {"mk", "age", "rmdir", "cs", "rel", "done", "dead"}]

\* ---- properties --------------------------------------------------------------
\* At most one process runs the locked command (two adds both passing the
\* duplicate check, or an append lost to set_status's rewrite).
MutualExclusion == Cardinality({p \in Procs : pc[p] = "cs"}) <= 1

Alias == [ pc    |-> pc,
           lock  |-> IF lockAt = None THEN "absent" ELSE <<"dir of", lockAt>>,
           old   |-> IF lockAt = None THEN "-" ELSE old[lockAt],
           alive |-> [p \in Procs |-> alive[p]] ]
=============================================================================
