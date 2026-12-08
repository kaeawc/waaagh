------------------------- MODULE MergeSensitiveLock -------------------------
(***************************************************************************)
(* The merge-sensitive path lock of skills/orchestrate/scripts/pr-merge.sh:*)
(* <state dir>/locks/sensitive-<cksum of the pattern>, a directory with    *)
(* files pr, pattern and at, one per merge-sensitive pattern a PR touches. *)
(* One pattern here; each process is a pr-merge.sh run for its own PR.     *)
(*                                                                         *)
(* After #525 (Flock = TRUE, NoAtIsZero = FALSE): every take, judgment,    *)
(* break and release runs under a kernel flock on <state dir>/             *)
(* sensitive.flock (fd 7; the kernel drops it when the run dies; children *)
(* run with fd 7 closed, so none keeps it).                                *)
(* Taking it: sens_guard (poll the flock up to ORCHESTRATE_SENSITIVE_LOCK_ *)
(*   WAIT s; not taken: exit 12). mkdir d. On failure: read pr and at; an  *)
(*   at that is missing or not a number reads the dir's own mtime (perl    *)
(*   stat; gone: busy). If owner is not this PR and the at (or, with none, *)
(*   the mtime) is under TTL (900 s): sens_unguard, exit 12 (busy). Else   *)
(*   rm -rf d, mkdir d (failure: exit 12). Then write pr, pattern, at into *)
(*   whatever dir is at the path (none: set -e exits 1); sens_unguard.     *)
(*   The pattern write changes nothing here and is left out.               *)
(* Then the merge-sensitive check and the merge (CS), with the flock free. *)
(* EXIT trap on_exit: after exit 8, 9 or 10 (a merge that may be in        *)
(*   flight) the lock is kept; else release_locks: sens_guard (not taken:  *)
(*   the lock is left to expire), if d/pr is this PR rm -rf d, unguard.    *)
(* Before #525 (Flock = FALSE, NoAtIsZero = TRUE): no flock, and a missing *)
(*   at reads as 0, so it is always older than TTL (the bug of #525).      *)
(* Flock = FALSE, NoAtIsZero = FALSE: the at rule fixed but no flock       *)
(*   (evidence only: two waiters both break one expired lock).             *)
(*                                                                         *)
(* One step = one file-system operation, one flock call, or one test of   *)
(* values read earlier. A dir is named by its maker (each run makes at     *)
(* most one that it keeps); Ghost (PR 0) is a run that ended before the    *)
(* model starts and left its lock: kept after exit 8/9/10 (at written), or *)
(* killed after its pr write (no at). Time: "at older than TTL" may turn   *)
(* on for a dir whose pr file names a run that has ended (or died), or,    *)
(* with Stall, any (a merge over 15 minutes: taken over by design). "mtime *)
(* older than TTL" may turn on for an at-less dir whose maker and pr       *)
(* writer have ended (or, with Stall, any); a write into the dir makes it  *)
(* fresh again. Not modelled: an older copy of pr-merge.sh (no flock)      *)
(* running beside a new one.                                               *)
(***************************************************************************)
EXTENDS Integers, FiniteSets

CONSTANTS
  N,          \* number of pr-merge.sh runs, each for its own PR, on one pattern
  Deaths,     \* may a run be killed (kill -9, no EXIT trap) at any step?
  Stall,      \* may a live run's at (or mtime) grow older than TTL?
  GhostLock,  \* the lock at the start: subset of {"absent", "kept", "noat"}
  Flock,      \* TRUE: the guard flock of #525; FALSE: none (before #525, or evidence)
  NoAtIsZero  \* TRUE: a missing at reads as 0, always expired (before #525)

Procs == 1..N
Ghost == 0
Pids  == {Ghost} \cup Procs
None  == -1
Ats   == {"none", "fresh", "old"}
Mts   == {"fresh", "old"}

VARIABLES
  flk,       \* the flock's holder, or None
  lockAt,    \* the dir at the lock path (by maker), or None
  dpr,       \* per dir: its pr file, or None
  dat,       \* per dir: its at file: "none", "fresh" (under TTL) or "old"
  dmt,       \* per dir: its mtime: "fresh" (under TTL) or "old"
  pc,        \* per run
  rdOwner,   \* per run: the owner read
  rdAt,      \* per run: the at read
  rdMt,      \* per run: the mtime read ("gone" when the dir was not there)
  broke,     \* ghost: a break removed the dir of a live run
  reclaimed, \* ghost: some break removed a dir (for the reachability configs)
  busyNoAt   \* ghost: some run was busy on an at-less dir (for the reachability configs)

vars == <<flk, lockAt, dpr, dat, dmt, pc, rdOwner, rdAt, rdMt, broke, reclaimed, busyNoAt>>

Init == /\ flk = None
        /\ \E g \in GhostLock :
             /\ lockAt = IF g = "absent" THEN None ELSE Ghost
             /\ dpr = [d \in Pids |-> IF d = Ghost /\ g # "absent" THEN Ghost ELSE None]
             /\ dat = [d \in Pids |-> IF d = Ghost /\ g = "kept" THEN "fresh" ELSE "none"]
        /\ dmt = [d \in Pids |-> "fresh"]
        /\ pc = [p \in Procs |-> "fl"]
        /\ rdOwner = [p \in Procs |-> None]
        /\ rdAt = [p \in Procs |-> "none"]
        /\ rdMt = [p \in Procs |-> "fresh"]
        /\ broke = FALSE /\ reclaimed = FALSE /\ busyNoAt = FALSE

Go(p, l) == pc' = [pc EXCEPT ![p] = l]
Ended(x) == IF x = Ghost THEN TRUE ELSE pc[x] \in {"done", "dead"}
NewDir(p) == /\ lockAt' = p
             /\ dpr' = [dpr EXCEPT ![p] = None]
             /\ dat' = [dat EXCEPT ![p] = "none"]
             /\ dmt' = [dmt EXCEPT ![p] = "fresh"]
KeepFs == UNCHANGED <<lockAt, dpr, dat, dmt>>
KeepRd == UNCHANGED <<rdOwner, rdAt, rdMt>>
KeepGh == UNCHANGED <<broke, reclaimed, busyNoAt>>
Unlock(p) == flk' = IF flk = p THEN None ELSE flk

\* sens_guard: take the flock when it is free; while another run holds it, wait or give up.
\* Giving up while taking: exit 12 (nothing taken, nothing to release). Giving up in
\* release_locks: the lock is left to expire.
Guard(p, from, to) ==
  /\ pc[p] = from
  /\ \/ /\ ~Flock \/ flk = None
        /\ flk' = IF Flock THEN p ELSE flk
        /\ Go(p, to)
     \/ /\ Flock /\ flk \notin {None, p}
        /\ Go(p, "done") /\ UNCHANGED flk
  /\ KeepFs /\ KeepRd /\ KeepGh
FlockTry(p) == Guard(p, "fl", "mk")
RelFl(p)    == Guard(p, "relfl", "relrd")

\* sens_unguard (exec 7>&-): the kernel drops the flock.
UnGuard(p, from, to) == /\ pc[p] = from /\ Unlock(p) /\ Go(p, to)
                        /\ KeepFs /\ KeepRd /\ KeepGh
UnFl0(p)   == UnGuard(p, "unfl0", "cs")      \* after the at write: check and merge unguarded
Busy(p)    == UnGuard(p, "busy", "relfl")    \* exit 12; on_exit runs release_locks
RelUnFl(p) == UnGuard(p, "relunfl", "done")

Mk(p) == /\ pc[p] = "mk"
         /\ IF lockAt = None THEN NewDir(p) /\ Go(p, "wpr")
                             ELSE Go(p, "rdown") /\ KeepFs
         /\ UNCHANGED flk /\ KeepRd /\ KeepGh

\* read -r owner < "$d/pr"
RdOwn(p) == /\ pc[p] = "rdown"
            /\ rdOwner' = [rdOwner EXCEPT ![p] = IF lockAt = None THEN None ELSE dpr[lockAt]]
            /\ Go(p, "rdat")
            /\ UNCHANGED <<flk, rdAt, rdMt>> /\ KeepFs /\ KeepGh
\* read -r at < "$d/at"; none and the fix: read the dir's mtime next.
RdAt(p) == /\ pc[p] = "rdat"
           /\ LET a == IF lockAt = None THEN "none" ELSE dat[lockAt]
              IN /\ rdAt' = [rdAt EXCEPT ![p] = a]
                 /\ Go(p, IF a = "none" /\ ~NoAtIsZero THEN "rdmt" ELSE "judge")
           /\ UNCHANGED <<flk, rdOwner, rdMt>> /\ KeepFs /\ KeepGh
\* age=$(perl ... stat "$d"): the dir's mtime; gone reads as busy.
RdMt(p) == /\ pc[p] = "rdmt"
           /\ rdMt' = [rdMt EXCEPT ![p] = IF lockAt = None THEN "gone" ELSE dmt[lockAt]]
           /\ Go(p, "judge")
           /\ UNCHANGED <<flk, rdOwner, rdAt>> /\ KeepFs /\ KeepGh
\* Another PR's lock under TTL: busy. A missing at: before #525 expired, after it by mtime.
Judge(p) == /\ pc[p] = "judge"
            /\ LET expired == \/ rdAt[p] = "old"
                              \/ rdAt[p] = "none" /\ (NoAtIsZero \/ rdMt[p] = "old")
                   busy == rdOwner[p] # p /\ ~expired
               IN /\ Go(p, IF busy THEN "busy" ELSE "rm")
                  /\ busyNoAt' = (busyNoAt \/ (busy /\ rdAt[p] = "none"))
            /\ UNCHANGED <<flk, broke, reclaimed>> /\ KeepFs /\ KeepRd
\* rm -rf "$d": whatever dir is there goes.
Rm(p) == /\ pc[p] = "rm"
         /\ broke' = (broke \/ (lockAt \in Procs /\ ~Ended(lockAt)))
         /\ reclaimed' = (reclaimed \/ lockAt # None)
         /\ lockAt' = None /\ Go(p, "mk2")
         /\ UNCHANGED <<flk, dpr, dat, dmt, busyNoAt>> /\ KeepRd
\* mkdir "$d" || exit 12 (unguard first)
Mk2(p) == /\ pc[p] = "mk2"
          /\ IF lockAt = None THEN NewDir(p) /\ Go(p, "wpr")
                              ELSE Go(p, "busy") /\ KeepFs
          /\ UNCHANGED flk /\ KeepRd /\ KeepGh
\* printf '%s\n' "$pr" > "$d/pr"; no dir: set -e exits 1 (on_exit: release_locks).
WPr(p) == /\ pc[p] = "wpr"
          /\ IF lockAt # None
               THEN /\ dpr' = [dpr EXCEPT ![lockAt] = p] /\ dmt' = [dmt EXCEPT ![lockAt] = "fresh"]
                    /\ Go(p, "wat")
               ELSE Go(p, "busy") /\ UNCHANGED <<dpr, dmt>>
          /\ UNCHANGED <<flk, lockAt, dat>> /\ KeepRd /\ KeepGh
\* printf '%s\n' "$snow" > "$d/at"
WAt(p) == /\ pc[p] = "wat"
          /\ IF lockAt # None
               THEN /\ dat' = [dat EXCEPT ![lockAt] = "fresh"] /\ dmt' = [dmt EXCEPT ![lockAt] = "fresh"]
                    /\ Go(p, "unfl0")
               ELSE Go(p, "busy") /\ UNCHANGED <<dat, dmt>>
          /\ UNCHANGED <<flk, lockAt, dpr>> /\ KeepRd /\ KeepGh
\* The check and the merge end: exit 8/9/10 keeps the lock, any other exit releases.
Merge(p) == /\ pc[p] = "cs"
            /\ \/ Go(p, "relfl")
               \/ Go(p, "done")
            /\ UNCHANGED flk /\ KeepFs /\ KeepRd /\ KeepGh
\* release_locks, under the guard: read -r o < "$d/pr"; [[ $o == $pr ]] && rm -rf "$d"
RelRd(p) == /\ pc[p] = "relrd"
            /\ Go(p, IF lockAt # None /\ dpr[lockAt] = p THEN "relrm" ELSE "relunfl")
            /\ UNCHANGED flk /\ KeepFs /\ KeepRd /\ KeepGh
RelRm(p) == /\ pc[p] = "relrm"
            /\ lockAt' = None /\ Go(p, "relunfl")
            /\ UNCHANGED <<flk, dpr, dat, dmt>> /\ KeepRd /\ KeepGh

\* kill -9: no trap; the kernel drops its flock (no child keeps fd 7), its dir stays.
Die(p) == /\ Deaths /\ pc[p] \notin {"done", "dead"}
          /\ Go(p, "dead") /\ Unlock(p) /\ KeepFs /\ KeepRd /\ KeepGh
\* The at of the dir at the path passes TTL.
Expire(d) == /\ lockAt = d /\ dat[d] = "fresh"
             /\ (Stall \/ (dpr[d] # None /\ Ended(dpr[d])))
             /\ dat' = [dat EXCEPT ![d] = "old"]
             /\ UNCHANGED <<flk, lockAt, dpr, dmt, pc>> /\ KeepRd /\ KeepGh
\* The mtime of an at-less dir at the path passes TTL: nobody is writing into it.
MtAge(d) == /\ lockAt = d /\ dat[d] = "none" /\ dmt[d] = "fresh"
            /\ (Stall \/ (Ended(d) /\ IF dpr[d] = None THEN TRUE ELSE Ended(dpr[d])))
            /\ dmt' = [dmt EXCEPT ![d] = "old"]
            /\ UNCHANGED <<flk, lockAt, dpr, dat, pc>> /\ KeepRd /\ KeepGh

Next == \/ \E p \in Procs : \/ FlockTry(p) \/ Mk(p) \/ RdOwn(p) \/ RdAt(p) \/ RdMt(p)
                            \/ Judge(p) \/ Rm(p) \/ Mk2(p) \/ WPr(p) \/ WAt(p) \/ UnFl0(p)
                            \/ Busy(p) \/ Merge(p) \/ RelFl(p) \/ RelRd(p) \/ RelRm(p)
                            \/ RelUnFl(p) \/ Die(p)
        \/ \E d \in Pids : Expire(d) \/ MtAge(d)

Spec == Init /\ [][Next]_vars

TypeOK == /\ flk \in Procs \cup {None}
          /\ lockAt \in Pids \cup {None}
          /\ dpr \in [Pids -> Pids \cup {None}]
          /\ dat \in [Pids -> Ats]
          /\ dmt \in [Pids -> Mts]
          /\ rdOwner \in [Procs -> Pids \cup {None}]
          /\ rdAt \in [Procs -> Ats]
          /\ rdMt \in [Procs -> Mts \cup {"gone"}]
          /\ broke \in BOOLEAN /\ reclaimed \in BOOLEAN /\ busyNoAt \in BOOLEAN

\* ---- properties --------------------------------------------------------------
\* At most one run checks and merges over the pattern at a time.
MutualExclusion == Cardinality({p \in Procs : pc[p] = "cs"}) <= 1

\* A break removes only an ended run's dir, never a live one's (with no merge over TTL): the
\* half-written lock of #525 and the double break of two waiters.
NoLiveBreak == ~broke

\* Reachability (expected violated, so the passing configurations are not vacuous): a left
\* lock is broken and a run then merges; a run is busy on an at-less lock.
NoReclaim == ~(reclaimed /\ \E p \in Procs : pc[p] = "cs")
NoBusyOnNoAt == ~busyNoAt

Show(x) == IF x = None THEN "-" ELSE x
Alias == [ pc    |-> pc,
           flock |-> IF flk = None THEN "free" ELSE <<"held by", flk>>,
           lock  |-> IF lockAt = None THEN "absent"
                     ELSE <<"dir of", lockAt, "pr", Show(dpr[lockAt]), "at", dat[lockAt],
                            "mtime", dmt[lockAt]>>,
           read  |-> [p \in Procs |-> <<Show(rdOwner[p]), rdAt[p], rdMt[p]>>] ]
=============================================================================
