--------------------------- MODULE SharedBuildLock ---------------------------
(***************************************************************************)
(* The build lock of skills/orchestrate/scripts/shared-build.sh (lock_take *)
(* and lock_release): <build root>/shared/<key>.lock, a directory with an  *)
(* owner file (PID, the time it was taken, lane), written by one printf.   *)
(*                                                                         *)
(* The wait loop: lock_take; on failure nap and try again (the --wait      *)
(* deadline only ends a waiter, and a finished build only lets one reuse   *)
(* it: both are left out, a build may fail and leave no marker).           *)
(* lock_take (run as `if lock_take`, so set -e is off inside it):          *)
(*   mkdir lock: on success printf pid/now/lane > lock/owner, return 0.    *)
(*   Else pid=line 1 and at=line 2 of lock/owner (empty when absent).      *)
(*   Stale when the pid is a number that fails kill -0, or at is a number  *)
(*   older than MAX_AGE (7200 s), or the pid is empty and `find lock       *)
(*   -maxdepth 0 -mmin +1` prints the lock. Stale: mv lock to a unique     *)
(*   tombstone, rm -rf it (whatever dir the mv moved); then mkdir lock, on *)
(*   success write the owner file and return 0. Return 1.                  *)
(* lock_release (after the build, and again in the EXIT trap): if line 1   *)
(*   of lock/owner is $$, rm -rf lock (by path).                           *)
(*                                                                         *)
(* One step = one file-system operation or one test of values read        *)
(* earlier; the two seds of lock/owner are one read (the file is written   *)
(* by one printf). A dir is named by its maker (each process makes at     *)
(* most one: it then holds or has lost it); Ghost is a holder that died    *)
(* before the model starts. The owner write lands in whatever dir is at    *)
(* the path, and with none it fails and lock_take still returns 0. Time:   *)
(* "pid-less over 1 min" (by the dir's mtime, which the owner write        *)
(* renews) may turn on for a dir whose maker is dead or, with Stall, any;  *)
(* "at older than MAX_AGE" for an owner that is dead or, with Stall, any   *)
(* (a build over 2 hours is broken by design). PIDs are not reused.        *)
(***************************************************************************)
EXTENDS Integers, FiniteSets

CONSTANTS
  N,          \* number of shared-build.sh processes on one key (3)
  Deaths,     \* may a process be killed (kill -9, no EXIT trap) at any step?
  Stall,      \* may a live process's lock grow old (see above)?
  GhostLock   \* how the lock may start out: a subset of {"absent", "pid", "empty"}

Procs == 1..N
Ghost == 0
Pids  == {Ghost} \cup Procs
None  == -1

VARIABLES
  lockAt,  \* the dir at the lock path (by maker), or None
  own,     \* per dir: the pid in its owner file, or None
  pidless1m, \* per dir: pid-less and its mtime over 1 min old
  aged,    \* per dir: its owner's `at` older than MAX_AGE
  alive,   \* per PID
  pc,      \* per process
  rd,      \* per process: the pid read from lock/owner
  rdAged   \* per process: the `at` read was older than MAX_AGE

vars == <<lockAt, own, pidless1m, aged, alive, pc, rd, rdAged>>

Init == /\ \E g \in GhostLock :
             /\ lockAt = IF g = "absent" THEN None ELSE Ghost
             /\ own = [d \in Pids |-> IF d = Ghost /\ g = "pid" THEN Ghost ELSE None]
        /\ pidless1m = [d \in Pids |-> FALSE]
        /\ aged = [d \in Pids |-> FALSE]
        /\ alive = [x \in Pids |-> x # Ghost]
        /\ pc = [p \in Procs |-> "mk"]
        /\ rd = [p \in Procs |-> None]
        /\ rdAged = [p \in Procs |-> FALSE]

Go(p, l) == pc' = [pc EXCEPT ![p] = l]
Exit(p)  == Go(p, "done") /\ alive' = [alive EXCEPT ![p] = FALSE]
\* A successful mkdir: a new, empty dir of p's.
NewDir(p) == /\ lockAt' = p
             /\ own' = [own EXCEPT ![p] = None]
             /\ pidless1m' = [pidless1m EXCEPT ![p] = FALSE]
             /\ aged' = [aged EXCEPT ![p] = FALSE]
KeepFs == UNCHANGED <<lockAt, own, pidless1m, aged>>

\* ---- lock_take --------------------------------------------------------------
Mk(p) == /\ pc[p] = "mk"
         /\ IF lockAt = None THEN NewDir(p) /\ Go(p, "wown")
                             ELSE Go(p, "rd") /\ KeepFs
         /\ UNCHANGED <<alive, rd, rdAged>>

\* printf ... > "$lock/owner"; return 0 (a failed write too).
WOwn(p) == /\ pc[p] = "wown"
           /\ IF lockAt # None
                THEN /\ own' = [own EXCEPT ![lockAt] = p]
                     /\ pidless1m' = [pidless1m EXCEPT ![lockAt] = FALSE]
                     /\ aged' = [aged EXCEPT ![lockAt] = FALSE]
                ELSE UNCHANGED <<own, pidless1m, aged>>
           /\ Go(p, "cs")
           /\ UNCHANGED <<lockAt, alive, rd, rdAged>>

\* pid=$(sed -n 1p lock/owner); at=$(sed -n 2p lock/owner)
Rd(p) == /\ pc[p] = "rd"
         /\ rd' = [rd EXCEPT ![p] = IF lockAt = None THEN None ELSE own[lockAt]]
         /\ rdAged' = [rdAged EXCEPT ![p] = lockAt # None /\ own[lockAt] # None /\ aged[lockAt]]
         /\ Go(p, "judge")
         /\ KeepFs /\ UNCHANGED alive

\* The stale test: kill -0 on the pid read, the age of the at read, and for
\* an empty pid the find on the lock path now. Not stale: return 1, nap, retry.
Judge(p) == /\ pc[p] = "judge"
            /\ LET stale == \/ rd[p] # None /\ ~alive[rd[p]]
                            \/ rdAged[p]
                            \/ rd[p] = None /\ lockAt # None /\ pidless1m[lockAt]
               IN Go(p, IF stale THEN "mv" ELSE "mk")
            /\ KeepFs /\ UNCHANGED <<alive, rd, rdAged>>

\* mv "$lock" "$tomb" && rm -rf "$tomb": whatever dir is there goes.
Mv(p) == /\ pc[p] = "mv"
         /\ lockAt' = None
         /\ Go(p, "mk2")
         /\ UNCHANGED <<own, pidless1m, aged, alive, rd, rdAged>>

\* mkdir "$lock" again: on success write the owner file; else return 1.
Mk2(p) == /\ pc[p] = "mk2"
          /\ IF lockAt = None THEN NewDir(p) /\ Go(p, "wown")
                              ELSE Go(p, "mk") /\ KeepFs
          /\ UNCHANGED <<alive, rd, rdAged>>

\* ---- the build, then lock_release -----------------------------------------------
Build(p) == /\ pc[p] = "cs" /\ Go(p, "rel")
            /\ KeepFs /\ UNCHANGED <<alive, rd, rdAged>>
\* [[ "$(sed -n 1p "$lock/owner")" == "$$" ]]
Rel(p) == /\ pc[p] = "rel"
          /\ IF lockAt # None /\ own[lockAt] = p THEN Go(p, "relrm") /\ UNCHANGED alive
                                                 ELSE Exit(p)
          /\ KeepFs /\ UNCHANGED <<rd, rdAged>>
\* && rm -rf "$lock"
RelRm(p) == /\ pc[p] = "relrm"
            /\ lockAt' = None
            /\ Exit(p)
            /\ UNCHANGED <<own, pidless1m, aged, rd, rdAged>>

\* ---- the environment -------------------------------------------------------
Die(p) == /\ Deaths /\ pc[p] \notin {"done", "dead"}
          /\ Go(p, "dead") /\ alive' = [alive EXCEPT ![p] = FALSE]
          /\ KeepFs /\ UNCHANGED <<rd, rdAged>>
OldPidless(d) == /\ lockAt = d /\ own[d] = None /\ ~pidless1m[d] /\ (Stall \/ ~alive[d])
                 /\ pidless1m' = [pidless1m EXCEPT ![d] = TRUE]
                 /\ UNCHANGED <<lockAt, own, aged, alive, pc, rd, rdAged>>
OldAt(d) == /\ lockAt = d /\ own[d] # None /\ ~aged[d] /\ (Stall \/ ~alive[own[d]])
            /\ aged' = [aged EXCEPT ![d] = TRUE]
            /\ UNCHANGED <<lockAt, own, pidless1m, alive, pc, rd, rdAged>>

Next == \/ \E p \in Procs : \/ Mk(p) \/ WOwn(p) \/ Rd(p) \/ Judge(p) \/ Mv(p) \/ Mk2(p)
                            \/ Build(p) \/ Rel(p) \/ RelRm(p) \/ Die(p)
        \/ \E d \in Pids : OldPidless(d) \/ OldAt(d)

Spec == Init /\ [][Next]_vars

TypeOK == /\ lockAt \in Pids \cup {None}
          /\ own \in [Pids -> Pids \cup {None}]
          /\ rd \in [Procs -> Pids \cup {None}]

\* ---- properties --------------------------------------------------------------
\* At most one process builds the key (between lock_take returning 0 and its
\* lock_release).
MutualExclusion == Cardinality({p \in Procs : pc[p] = "cs"}) <= 1

Show(x) == IF x = None THEN "-" ELSE x
Alias == [ pc    |-> pc,
           lock  |-> IF lockAt = None THEN "absent"
                     ELSE <<"dir of", lockAt, "owner", Show(own[lockAt])>>,
           read  |-> [p \in Procs |-> Show(rd[p])],
           alive |-> [p \in Procs |-> alive[p]] ]
=============================================================================
