------------------------------ MODULE FlockLock ------------------------------
(***************************************************************************)
(* The replacement for main-sync.sh's mkdir lock: a kernel flock on an fd. *)
(* The kernel owns the lock: try-lock (flock -n) is atomic, and the lock   *)
(* is released when the last fd to it closes, which a process's death      *)
(* does. A holder may start a long-lived child (the fetch timeout's        *)
(* watchdog, say); with Inherit = TRUE the child gets the fd too, with     *)
(* FALSE the fd is closed for children.                                    *)
(*                                                                         *)
(* Limits: one open file description on one lock file (no unlink or       *)
(* recreate of the path, the classic flock double hold); DeadHolderFree    *)
(* and NoOrphanHold (Inherit = FALSE) hold by construction, so they check  *)
(* the kernel axioms as written here, not the script.                      *)
(***************************************************************************)
EXTENDS Integers, FiniteSets

CONSTANTS N, Inherit

Procs == 1..N
Kid(p) == p + N                 \* the child process p may start
Ids == 1..(2 * N)

VARIABLES
  fds,     \* the processes whose open fd holds the lock: the kernel's view
  pc,      \* per main-sync.sh process: "try", "cs", "done", "dead"
  alive    \* per process, children included

vars == <<fds, pc, alive>>

Init == /\ fds = {}
        /\ pc = [p \in Procs |-> "try"]
        /\ alive = [x \in Ids |-> x \in Procs]

\* flock -n: atomic; it fails while any fd holds the lock (the script retries).
Try(p) == /\ pc[p] = "try" /\ fds = {}
          /\ fds' = {p} /\ pc' = [pc EXCEPT ![p] = "cs"] /\ UNCHANGED alive

\* While holding the lock, start a child that outlives this run.
Spawn(p) == /\ pc[p] = "cs" /\ ~alive[Kid(p)]
            /\ alive' = [alive EXCEPT ![Kid(p)] = TRUE]
            /\ fds' = IF Inherit THEN fds \cup {Kid(p)} ELSE fds
            /\ UNCHANGED pc

\* Normal exit after the fetch, or kill -9 at any step: the kernel closes the fd.
Leave(p) == /\ pc[p] = "cs"
            /\ pc' = [pc EXCEPT ![p] = "done"] /\ alive' = [alive EXCEPT ![p] = FALSE]
            /\ fds' = fds \ {p}
Die(p) == /\ pc[p] \in {"try", "cs"}
          /\ pc' = [pc EXCEPT ![p] = "dead"] /\ alive' = [alive EXCEPT ![p] = FALSE]
          /\ fds' = fds \ {p}
KidExit(p) == /\ alive[Kid(p)]
              /\ alive' = [alive EXCEPT ![Kid(p)] = FALSE] /\ fds' = fds \ {Kid(p)}
              /\ UNCHANGED pc

Next == \E p \in Procs : Try(p) \/ Spawn(p) \/ Leave(p) \/ Die(p) \/ KidExit(p)
Spec == Init /\ [][Next]_vars

\* At most one main-sync.sh between taking the lock and exiting.
MutualExclusion == Cardinality({p \in Procs : pc[p] = "cs"}) <= 1

\* Only live processes hold the lock: a dead holder's lock is free at once.
DeadHolderFree == \A x \in fds : alive[x]

\* The lock is held only while a main-sync.sh is in its critical section.
\* With Inherit, a surviving child breaks this: a liveness problem (every
\* waiter times out until the child exits), not a safety one.
NoOrphanHold == fds # {} => \E p \in Procs : pc[p] = "cs"

Alias == [pc |-> pc, fds |-> fds, alive |-> alive]
=============================================================================
