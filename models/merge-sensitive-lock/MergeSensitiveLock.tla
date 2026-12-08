------------------------- MODULE MergeSensitiveLock -------------------------
(***************************************************************************)
(* The merge-sensitive path lock of skills/orchestrate/scripts/pr-merge.sh:*)
(* <state dir>/locks/sensitive-<cksum of the pattern>, a directory with    *)
(* files pr, pattern and at, one per merge-sensitive pattern a PR touches. *)
(* One pattern here; each process is a pr-merge.sh run for its own PR.     *)
(*                                                                         *)
(* Taking it (top-level code, set -e on):                                  *)
(*   mkdir d. On failure: owner=$(cat d/pr), at=$(cat d/at || echo 0) (a   *)
(*   missing or non-numeric at is 0). If owner is not this PR and now - at *)
(*   < TTL (900 s): exit 12 (busy). Else rm -rf d, mkdir d (failure: exit  *)
(*   12).                                                                  *)
(*   Then printf pr > d/pr; printf pattern > d/pattern; orch_now > d/at    *)
(*   (into whatever dir is at the path; with none the redirect fails and   *)
(*   set -e exits 1). The pattern write changes nothing here and is left   *)
(*   out.                                                                  *)
(* Then the merge-sensitive check and the merge (CS).                      *)
(* EXIT trap on_exit: after exit 8, 9 or 10 (a merge that may be in        *)
(*   flight) the lock is kept; else release_locks: if d/pr is this PR,     *)
(*   rm -rf d (by path).                                                   *)
(*                                                                         *)
(* One step = one file-system operation or one test of values read        *)
(* earlier. A dir is named by its maker (each run makes at most one that   *)
(* it keeps); Ghost (PR 0) is a run that ended before the model starts and *)
(* left its lock: kept after exit 8/9/10, or killed. Time: "at older than  *)
(* TTL" may turn on for a dir whose pr file names a run that has ended (or *)
(* died), or, with Stall, any (a merge over 15 minutes: taken over by      *)
(* design). A missing at reads as 0, so it is always older than TTL.       *)
(***************************************************************************)
EXTENDS Integers, FiniteSets

CONSTANTS
  N,          \* number of pr-merge.sh runs, each for its own PR, on one pattern
  Deaths,     \* may a run be killed (kill -9, no EXIT trap) at any step?
  Stall,      \* may a live run's at grow older than TTL?
  GhostLock   \* the lock at the start: subset of {"absent", "kept", "noat"}

Procs == 1..N
Ghost == 0
Pids  == {Ghost} \cup Procs
None  == -1
Ats   == {"none", "fresh", "old"}

VARIABLES
  lockAt,  \* the dir at the lock path (by maker), or None
  dpr,     \* per dir: its pr file, or None
  dat,     \* per dir: its at file: "none", "fresh" (under TTL) or "old"
  pc,      \* per run
  rdOwner, \* per run: the owner read
  rdAt     \* per run: the at read

vars == <<lockAt, dpr, dat, pc, rdOwner, rdAt>>

Init == /\ \E g \in GhostLock :
             /\ lockAt = IF g = "absent" THEN None ELSE Ghost
             /\ dpr = [d \in Pids |-> IF d = Ghost /\ g # "absent" THEN Ghost ELSE None]
             /\ dat = [d \in Pids |-> IF d = Ghost /\ g = "kept" THEN "fresh" ELSE "none"]
        /\ pc = [p \in Procs |-> "mk"]
        /\ rdOwner = [p \in Procs |-> None]
        /\ rdAt = [p \in Procs |-> "none"]

Go(p, l) == pc' = [pc EXCEPT ![p] = l]
Ended(x) == IF x = Ghost THEN TRUE ELSE pc[x] \in {"done", "dead"}
NewDir(p) == /\ lockAt' = p
             /\ dpr' = [dpr EXCEPT ![p] = None]
             /\ dat' = [dat EXCEPT ![p] = "none"]
KeepFs == UNCHANGED <<lockAt, dpr, dat>>
KeepRd == UNCHANGED <<rdOwner, rdAt>>

Mk(p) == /\ pc[p] = "mk"
         /\ IF lockAt = None THEN NewDir(p) /\ Go(p, "wpr")
                             ELSE Go(p, "rdown") /\ KeepFs
         /\ KeepRd

\* owner=$(cat "$d/pr")
RdOwn(p) == /\ pc[p] = "rdown"
            /\ rdOwner' = [rdOwner EXCEPT ![p] = IF lockAt = None THEN None ELSE dpr[lockAt]]
            /\ Go(p, "rdat")
            /\ KeepFs /\ UNCHANGED rdAt
\* at=$(cat "$d/at" || echo 0)
RdAt(p) == /\ pc[p] = "rdat"
           /\ rdAt' = [rdAt EXCEPT ![p] = IF lockAt = None THEN "none" ELSE dat[lockAt]]
           /\ Go(p, "judge")
           /\ KeepFs /\ UNCHANGED rdOwner
\* Another PR's lock under TTL: exit 12 (on_exit releases this PR's locks: none).
Judge(p) == /\ pc[p] = "judge"
            /\ Go(p, IF rdOwner[p] # p /\ rdAt[p] = "fresh" THEN "relrd" ELSE "rm")
            /\ KeepFs /\ KeepRd
\* rm -rf "$d": whatever dir is there goes.
Rm(p) == /\ pc[p] = "rm"
         /\ lockAt' = None /\ Go(p, "mk2")
         /\ UNCHANGED <<dpr, dat>> /\ KeepRd
\* mkdir "$d" || exit 12
Mk2(p) == /\ pc[p] = "mk2"
          /\ IF lockAt = None THEN NewDir(p) /\ Go(p, "wpr")
                              ELSE Go(p, "relrd") /\ KeepFs
          /\ KeepRd
\* printf '%s\n' "$pr" > "$d/pr"; no dir: set -e exits 1.
WPr(p) == /\ pc[p] = "wpr"
          /\ IF lockAt # None THEN dpr' = [dpr EXCEPT ![lockAt] = p] /\ Go(p, "wat")
                              ELSE Go(p, "relrd") /\ UNCHANGED dpr
          /\ UNCHANGED <<lockAt, dat>> /\ KeepRd
\* orch_now > "$d/at"
WAt(p) == /\ pc[p] = "wat"
          /\ IF lockAt # None THEN dat' = [dat EXCEPT ![lockAt] = "fresh"] /\ Go(p, "cs")
                              ELSE Go(p, "relrd") /\ UNCHANGED dat
          /\ UNCHANGED <<lockAt, dpr>> /\ KeepRd
\* The check and the merge end: exit 8/9/10 keeps the lock, any other exit releases.
Merge(p) == /\ pc[p] = "cs"
            /\ \/ Go(p, "relrd")
               \/ Go(p, "done")
            /\ KeepFs /\ KeepRd
\* release_locks: [[ -d "$d" && "$(cat "$d/pr")" == "$pr" ]] && rm -rf "$d"
RelRd(p) == /\ pc[p] = "relrd"
            /\ Go(p, IF lockAt # None /\ dpr[lockAt] = p THEN "relrm" ELSE "done")
            /\ KeepFs /\ KeepRd
RelRm(p) == /\ pc[p] = "relrm"
            /\ lockAt' = None /\ Go(p, "done")
            /\ UNCHANGED <<dpr, dat>> /\ KeepRd

Die(p) == /\ Deaths /\ pc[p] \notin {"done", "dead"}
          /\ Go(p, "dead") /\ KeepFs /\ KeepRd
\* The at of the dir at the path passes TTL.
Expire(d) == /\ lockAt = d /\ dat[d] = "fresh"
             /\ (Stall \/ (dpr[d] # None /\ Ended(dpr[d])))
             /\ dat' = [dat EXCEPT ![d] = "old"]
             /\ UNCHANGED <<lockAt, dpr, pc>> /\ KeepRd

Next == \/ \E p \in Procs : \/ Mk(p) \/ RdOwn(p) \/ RdAt(p) \/ Judge(p) \/ Rm(p) \/ Mk2(p)
                            \/ WPr(p) \/ WAt(p) \/ Merge(p) \/ RelRd(p) \/ RelRm(p) \/ Die(p)
        \/ \E d \in Pids : Expire(d)

Spec == Init /\ [][Next]_vars

TypeOK == /\ lockAt \in Pids \cup {None}
          /\ dpr \in [Pids -> Pids \cup {None}]
          /\ dat \in [Pids -> Ats]
          /\ rdOwner \in [Procs -> Pids \cup {None}]
          /\ rdAt \in [Procs -> Ats]

\* ---- properties --------------------------------------------------------------
\* At most one run checks and merges over the pattern at a time.
MutualExclusion == Cardinality({p \in Procs : pc[p] = "cs"}) <= 1

Show(x) == IF x = None THEN "-" ELSE x
Alias == [ pc    |-> pc,
           lock  |-> IF lockAt = None THEN "absent"
                     ELSE <<"dir of", lockAt, "pr", Show(dpr[lockAt]), "at", dat[lockAt]>>,
           read  |-> [p \in Procs |-> <<Show(rdOwner[p]), rdAt[p]>>] ]
=============================================================================
