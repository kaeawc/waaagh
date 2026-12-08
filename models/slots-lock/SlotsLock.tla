------------------------------ MODULE SlotsLock ------------------------------
(***************************************************************************)
(* skills/orchestrate/scripts/_slots.sh: a one-slot pool (an exclusive     *)
(* class, class-NAME, or boot / heavy, all claimed with N = 1) and its     *)
(* pool lock. slot_try runs inside `until slot=$(slot_try ...)`, so set -e *)
(* is off in it, and a slot_try that returns 1 is simply run again.        *)
(*                                                                         *)
(* slot_lock: up to 20 rounds: mkdir POOL/.lock; on success echo PID >     *)
(*   .lock/pid and return 0. Else owner=$(cat .lock/pid); stale when the   *)
(*   owner is a number that fails kill -0, or `find .lock -maxdepth 0      *)
(*   -mmin +1` prints it: mv .lock to a tombstone, rm -rf it, next round.  *)
(*   (Return 1 after 20 rounds: slot_try returns 1.) A wrapper whose       *)
(*   slot_try returned 1 sleeps and calls it again, or exits 75 at its     *)
(*   deadline (Wait).                                                      *)
(* slot_try, holding the lock, up to 3 scans of slot-1 (d):                *)
(*   if d is a dir and not slot_live (holder file with a PID alive, start  *)
(*   time matching) and (it has a holder file or is over 1 min old): mv d  *)
(*   to a tombstone, rm -rf it. Then mkdir d: on success printf the holder *)
(*   into d/.holder-PID and ln it to d/holder: both ok, the slot is won;   *)
(*   else the claim was lost, scan again. mkdir failing: no slot.          *)
(*   Then slot_unlock: if .lock/pid is PID, rm -rf .lock (by path).        *)
(* The wrapper runs its command, then slot_release in its EXIT trap: if    *)
(*   d/holder's PID is its own, rm -rf d (by path). No pool lock.          *)
(*                                                                         *)
(* One step = one file-system operation or one test of values read        *)
(* earlier, except the sweep verdict (the -d test, slot_live's reads, the  *)
(* -f test and the find), which is one step: the pool lock is meant to     *)
(* make it so. Dirs are named by their maker; a process makes a new one    *)
(* only when the path is free, so the name is not ambiguous. Ghost died    *)
(* before the model starts and may have left the lock, the slot, or both.  *)
(* Time: "over 1 min old" may turn on for a lock dir whose maker is dead   *)
(* (or, with Stall, any), and for a holder-less slot dir whose maker is    *)
(* dead (or, with Stall, any); the pid write renews the lock dir's mtime.  *)
(* PIDs are not reused (the start time handles that for slots).            *)
(***************************************************************************)
EXTENDS Integers, FiniteSets

CONSTANTS
  N,          \* number of wrappers claiming the one slot (3)
  Deaths,     \* may a wrapper be killed (kill -9, no EXIT trap) at any step?
  Stall,      \* may a live process's dir grow over 1 min old (see above)?
  GhostLock,  \* the pool lock at the start: subset of {"absent", "pid", "empty"}
  GhostSlot   \* the slot at the start: subset of {"absent", "held"} (held by Ghost)

Procs == 1..N
Ghost == 0
Pids  == {Ghost} \cup Procs
None  == -1

VARIABLES
  lockAt, lpid, lold,   \* the pool lock dir (by maker), its pid file, over 1 min
  slotAt, shold, sold,  \* the slot dir (by maker), its holder file, holder-less over 1 min
  tmpIn,   \* per process: the slot dir its .holder-PID was written into, or None
  got,     \* per process: slot_try won the slot
  alive,   \* per PID
  pc,      \* per process
  rd       \* per process: the pool lock owner read

vars == <<lockAt, lpid, lold, slotAt, shold, sold, tmpIn, got, alive, pc, rd>>

Init == /\ \E g \in GhostLock :
             /\ lockAt = IF g = "absent" THEN None ELSE Ghost
             /\ lpid = [d \in Pids |-> IF d = Ghost /\ g = "pid" THEN Ghost ELSE None]
        /\ \E s \in GhostSlot :
             /\ slotAt = IF s = "absent" THEN None ELSE Ghost
             /\ shold = [d \in Pids |-> IF d = Ghost /\ s = "held" THEN Ghost ELSE None]
        /\ lold = [d \in Pids |-> FALSE]
        /\ sold = [d \in Pids |-> FALSE]
        /\ tmpIn = [p \in Procs |-> None]
        /\ got = [p \in Procs |-> FALSE]
        /\ alive = [x \in Pids |-> x # Ghost]
        /\ pc = [p \in Procs |-> "lmk"]
        /\ rd = [p \in Procs |-> None]

Go(p, l) == pc' = [pc EXCEPT ![p] = l]
Exit(p)  == Go(p, "done") /\ alive' = [alive EXCEPT ![p] = FALSE]
LockFs == <<lockAt, lpid, lold>>
SlotFs == <<slotAt, shold, sold>>

\* ---- slot_lock ----------------------------------------------------------------
LMk(p) == /\ pc[p] = "lmk"
          /\ IF lockAt = None
               THEN /\ lockAt' = p /\ lpid' = [lpid EXCEPT ![p] = None]
                    /\ lold' = [lold EXCEPT ![p] = FALSE] /\ Go(p, "lwpid")
               ELSE Go(p, "lrd") /\ UNCHANGED LockFs
          /\ UNCHANGED <<slotAt, shold, sold, tmpIn, got, alive, rd>>

\* echo "$2" > "$lock/pid"; return 0 (into whatever dir is there; none: ignored).
LWPid(p) == /\ pc[p] = "lwpid"
            /\ IF lockAt # None
                 THEN lpid' = [lpid EXCEPT ![lockAt] = p] /\ lold' = [lold EXCEPT ![lockAt] = FALSE]
                 ELSE UNCHANGED <<lpid, lold>>
            /\ Go(p, "sweep")
            /\ UNCHANGED <<lockAt, slotAt, shold, sold, tmpIn, got, alive, rd>>

\* owner=$(cat "$lock/pid")
LRd(p) == /\ pc[p] = "lrd"
          /\ rd' = [rd EXCEPT ![p] = IF lockAt = None THEN None ELSE lpid[lockAt]]
          /\ Go(p, "ljudge")
          /\ UNCHANGED <<lockAt, lpid, lold, slotAt, shold, sold, tmpIn, got, alive>>

\* kill -0 on the owner read, or the find on the lock path now.
LJudge(p) == /\ pc[p] = "ljudge"
             /\ LET stale == \/ rd[p] # None /\ ~alive[rd[p]]
                             \/ lockAt # None /\ lold[lockAt]
                IN \/ Go(p, IF stale THEN "lmv" ELSE "lmk")
                   \/ ~stale /\ Go(p, "wait")   \* the 20th round: return 1
             /\ UNCHANGED <<lockAt, lpid, lold, slotAt, shold, sold, tmpIn, got, alive, rd>>

\* mv "$lock" "$tomb" && rm -rf "$tomb"; continue
LMv(p) == /\ pc[p] = "lmv"
          /\ lockAt' = None /\ Go(p, "lmk")
          /\ UNCHANGED <<lpid, lold, slotAt, shold, sold, tmpIn, got, alive, rd>>

\* ---- slot_try's scan, holding the pool lock -------------------------------------
Live(d) == shold[d] # None /\ alive[shold[d]]
Sweep(p) == /\ pc[p] = "sweep"
            /\ Go(p, IF slotAt # None /\ ~Live(slotAt) /\ (shold[slotAt] # None \/ sold[slotAt])
                       THEN "smv" ELSE "smk")
            /\ UNCHANGED <<lockAt, lpid, lold, slotAt, shold, sold, tmpIn, got, alive, rd>>
\* mv "$d" "$tomb" && rm -rf "$tomb": whatever dir is there goes.
SMv(p) == /\ pc[p] = "smv"
          /\ slotAt' = None /\ Go(p, "smk")
          /\ UNCHANGED <<lockAt, lpid, lold, shold, sold, tmpIn, got, alive, rd>>
\* mkdir "$d": on success write the holder; else no slot (rc 1), unlock.
SMk(p) == /\ pc[p] = "smk"
          /\ IF slotAt = None
               THEN /\ slotAt' = p /\ shold' = [shold EXCEPT ![p] = None]
                    /\ sold' = [sold EXCEPT ![p] = FALSE] /\ Go(p, "swr")
               ELSE Go(p, "ulrd") /\ UNCHANGED SlotFs
          /\ UNCHANGED <<lockAt, lpid, lold, tmpIn, got, alive, rd>>
\* printf ... > "$d/.holder-$pid": fails when no dir is there (lost: scan again).
SWr(p) == /\ pc[p] = "swr"
          /\ tmpIn' = [tmpIn EXCEPT ![p] = slotAt]
          /\ Go(p, IF slotAt = None THEN "sweep" ELSE "sln")
          /\ UNCHANGED <<lockAt, lpid, lold, slotAt, shold, sold, got, alive, rd>>
\* ln "$d/.holder-$pid" "$d/holder": the source must be in the dir there now,
\* and no holder yet. Else lost: scan again.
SLn(p) == /\ pc[p] = "sln"
          /\ IF slotAt # None /\ slotAt = tmpIn[p] /\ shold[slotAt] = None
               THEN /\ shold' = [shold EXCEPT ![slotAt] = p]
                    /\ got' = [got EXCEPT ![p] = TRUE] /\ Go(p, "ulrd")
               ELSE Go(p, "sweep") /\ UNCHANGED <<shold, got>>
          /\ UNCHANGED <<lockAt, lpid, lold, slotAt, sold, tmpIn, alive, rd>>

\* ---- slot_unlock -----------------------------------------------------------------
After(p) == IF got[p] THEN "run" ELSE "wait"
\* [[ "$(cat "$1/.lock/pid")" == "$2" ]]
ULRd(p) == /\ pc[p] = "ulrd"
           /\ Go(p, IF lockAt # None /\ lpid[lockAt] = p THEN "ulrm" ELSE After(p))
           /\ UNCHANGED <<lockAt, lpid, lold, slotAt, shold, sold, tmpIn, got, alive, rd>>
\* && rm -rf "$1/.lock"
ULRm(p) == /\ pc[p] = "ulrm"
           /\ lockAt' = None /\ Go(p, After(p))
           /\ UNCHANGED <<lpid, lold, slotAt, shold, sold, tmpIn, got, alive, rd>>

\* Between slot_try calls (it returned 1): the wrapper sleeps and tries again,
\* or its deadline has passed and it exits 75 (its PID is then dead).
Wait(p) == /\ pc[p] = "wait"
           /\ \/ Go(p, "lmk") /\ UNCHANGED alive
              \/ Exit(p)
           /\ UNCHANGED <<lockAt, lpid, lold, slotAt, shold, sold, tmpIn, got, rd>>

\* ---- the command, then slot_release (EXIT trap) ----------------------------------
Run(p) == /\ pc[p] = "run" /\ Go(p, "srel")
          /\ UNCHANGED <<lockAt, lpid, lold, slotAt, shold, sold, tmpIn, got, alive, rd>>
\* [[ -f "$1/holder" ]]; pid=line 1; [[ "$pid" == "$2" ]]
SRel(p) == /\ pc[p] = "srel"
           /\ IF slotAt # None /\ shold[slotAt] = p THEN Go(p, "srm") /\ UNCHANGED alive
                                                   ELSE Exit(p)
           /\ UNCHANGED <<lockAt, lpid, lold, slotAt, shold, sold, tmpIn, got, rd>>
\* && rm -rf "$1"
SRm(p) == /\ pc[p] = "srm"
          /\ slotAt' = None /\ Exit(p)
          /\ UNCHANGED <<lockAt, lpid, lold, shold, sold, tmpIn, got, rd>>

\* ---- the environment -------------------------------------------------------
Die(p) == /\ Deaths /\ pc[p] \notin {"done", "dead"}
          /\ Go(p, "dead") /\ alive' = [alive EXCEPT ![p] = FALSE]
          /\ UNCHANGED <<lockAt, lpid, lold, slotAt, shold, sold, tmpIn, got, rd>>
LockOld(d) == /\ lockAt = d /\ ~lold[d] /\ (Stall \/ ~alive[d])
              /\ lold' = [lold EXCEPT ![d] = TRUE]
              /\ UNCHANGED <<lockAt, lpid, slotAt, shold, sold, tmpIn, got, alive, pc, rd>>
SlotOld(d) == /\ slotAt = d /\ shold[d] = None /\ ~sold[d] /\ (Stall \/ ~alive[d])
              /\ sold' = [sold EXCEPT ![d] = TRUE]
              /\ UNCHANGED <<lockAt, lpid, lold, slotAt, shold, tmpIn, got, alive, pc, rd>>

Next == \/ \E p \in Procs : \/ LMk(p) \/ LWPid(p) \/ LRd(p) \/ LJudge(p) \/ LMv(p)
                            \/ Sweep(p) \/ SMv(p) \/ SMk(p) \/ SWr(p) \/ SLn(p)
                            \/ ULRd(p) \/ ULRm(p) \/ Wait(p) \/ Run(p) \/ SRel(p) \/ SRm(p)
                            \/ Die(p)
        \/ \E d \in Pids : LockOld(d) \/ SlotOld(d)

Spec == Init /\ [][Next]_vars

TypeOK == /\ lockAt \in Pids \cup {None}
          /\ slotAt \in Pids \cup {None}
          /\ lpid \in [Pids -> Pids \cup {None}]
          /\ shold \in [Pids -> Pids \cup {None}]
          /\ tmpIn \in [Procs -> Pids \cup {None}]

\* ---- properties --------------------------------------------------------------
LockHeld == {"lwpid", "sweep", "smv", "smk", "swr", "sln", "ulrd", "ulrm"}
\* At most one process between winning the pool lock's mkdir and its slot_unlock.
PoolLockExclusion == Cardinality({p \in Procs : pc[p] \in LockHeld}) <= 1
\* The one slot: at most one wrapper runs its command in it.
SlotExclusion == Cardinality({p \in Procs : pc[p] = "run"}) <= 1

Show(x) == IF x = None THEN "-" ELSE x
Alias == [ pc    |-> pc,
           lock  |-> IF lockAt = None THEN "absent" ELSE <<"dir of", lockAt, "pid", Show(lpid[lockAt])>>,
           slot  |-> IF slotAt = None THEN "absent" ELSE <<"dir of", slotAt, "holder", Show(shold[slotAt])>>,
           read  |-> [p \in Procs |-> Show(rd[p])],
           alive |-> [p \in Procs |-> alive[p]] ]
=============================================================================
