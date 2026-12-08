------------------------------ MODULE SlotsLock ------------------------------
(***************************************************************************)
(* skills/orchestrate/scripts/_slots.sh: a one-slot pool (an exclusive     *)
(* class, class-NAME, or boot / heavy, all claimed with N = 1) and its     *)
(* pool lock, after #524. slot_try runs inside `until slot=$(slot_try      *)
(* ...)`, so set -e is off in it, and a slot_try that returns 1 is simply  *)
(* run again.                                                              *)
(*                                                                         *)
(* slot_lock: open POOL/.lock.flock on fd 8; up to 20 rounds: try the      *)
(*   flock (non-blocking; once held, kept across rounds); holding it,      *)
(*   mkdir POOL/.lock: on success write start, then pid (this process's)   *)
(*   into it, return 0 (a write that fails: rm, rmdir, return 1). Else     *)
(*   slot_lock_busy: [[ -d ]] (gone: mkdir again); read pid and start; a   *)
(*   pid whose process lives (same start) is busy, a pid-less dir is busy  *)
(*   until `find -mmin +1` prints it; else re-read pid and start and, only *)
(*   if unchanged, rm -f pid start and rmdir (whatever dir is at the path; *)
(*   gone: busy), then mkdir again at once. Busy: nap, next round. After   *)
(*   20 rounds close fd 8 (the kernel drops the flock), return 1. A        *)
(*   wrapper whose slot_try returned 1 sleeps and calls it again, or exits *)
(*   75 at its deadline (Wait).                                            *)
(* slot_try, holding the lock, up to 3 scans of slot-1 (d):                *)
(*   if d is a dir and not slot_live (holder file with a PID alive, start  *)
(*   time matching) and (it has a holder file or is over 1 min old): mv d  *)
(*   to a tombstone, rm -rf it. Then mkdir d: on success printf the holder *)
(*   into d/.holder-PID and ln it to d/holder: both ok, the slot is won;   *)
(*   else the claim was lost, scan again. mkdir failing: no slot.          *)
(*   Then slot_unlock: if .lock's pid and start are this process's, rm -f  *)
(*   them and rmdir .lock (by path); close fd 8 (the flock is dropped).    *)
(* The wrapper runs its command (fd 8 is closed: it never holds the        *)
(*   flock), then slot_release in its EXIT trap: if d/holder's PID is its  *)
(*   own, rm -rf d (by path). No pool lock.                                *)
(*                                                                         *)
(* One step = one file-system operation or one test of values read        *)
(* earlier, except: the sweep verdict (the -d test, slot_live's reads, the *)
(* -f test and the find), which is one step, as is reading pid and start  *)
(* (their writer writes both, start first, before anyone may judge; a     *)
(* pid-less dir is judged by age). The flock is what makes the sweep       *)
(* verdict safe as one step: every process that makes or moves a slot dir *)
(* holds it, and slot_release removes only its own live claim, which a     *)
(* sweep never judges stale. Dirs are named by their maker; a process      *)
(* makes a new one only when the path is free, so the name is not         *)
(* ambiguous. Ghost died before the model starts and may have left the     *)
(* lock (with its pid, or pid-less), the slot, or both. Time: "over 1 min  *)
(* old" may turn on for a pid-less lock dir whose maker is dead (or, with  *)
(* Stall, any), and for a holder-less slot dir whose maker is dead (or,    *)
(* with Stall, any). PIDs are not reused (the start time handles that).   *)
(* Older copies (no flock; a lock with a pid and no start, broken by age)  *)
(* are not modelled. With Flock = FALSE the flock always succeeds and      *)
(* excludes nobody: the dir alone (evidence only).                         *)
(***************************************************************************)
EXTENDS Integers, FiniteSets

CONSTANTS
  N,          \* number of wrappers claiming the one slot (3)
  Deaths,     \* may a wrapper be killed (kill -9, no EXIT trap) at any step?
  Stall,      \* may a live process's dir grow over 1 min old (see above)?
  GhostLock,  \* the pool lock at the start: subset of {"absent", "pid", "empty"}
  GhostSlot,  \* the slot at the start: subset of {"absent", "held"} (held by Ghost)
  Flock       \* TRUE: the script; FALSE: no flock, the dir alone (evidence only)

Procs == 1..N
Ghost == 0
Pids  == {Ghost} \cup Procs
None  == -1

VARIABLES
  flk,                  \* the pool flock's holder, or None
  lockAt, lpid, lold,   \* the pool lock dir (by maker), its pid (and start), pid-less over 1 min
  slotAt, shold, sold,  \* the slot dir (by maker), its holder file, holder-less over 1 min
  tmpIn,   \* per process: the slot dir its .holder-PID was written into, or None
  got,     \* per process: slot_try won the slot
  alive,   \* per PID
  pc,      \* per process
  rd,      \* per process: the pool lock pid slot_lock_busy read
  broke    \* ghost: a pool lock dir was removed while its maker was alive

vars == <<flk, lockAt, lpid, lold, slotAt, shold, sold, tmpIn, got, alive, pc, rd, broke>>

Init == /\ flk = None
        /\ \E g \in GhostLock :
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
        /\ pc = [p \in Procs |-> "lflock"]
        /\ rd = [p \in Procs |-> None]
        /\ broke = FALSE

Go(p, l) == pc' = [pc EXCEPT ![p] = l]
Exit(p)  == Go(p, "done") /\ alive' = [alive EXCEPT ![p] = FALSE]
Unflock(p) == flk' = IF flk = p THEN None ELSE flk
LockFs == <<lockAt, lpid, lold>>
SlotFs == <<slotAt, shold, sold>>

\* ---- slot_lock ----------------------------------------------------------------
\* The 20th round ends busy: close fd 8, return 1 (the wrapper waits).
GiveUp(p) == Go(p, "wait") /\ Unflock(p)
\* Busy: the next round (mkdir again, the flock kept), or give up.
Busy(p) == \/ Go(p, "lmk") /\ UNCHANGED flk
           \/ GiveUp(p)

\* flock_try: the flock if nobody has it (Flock = FALSE: always, excluding nobody).
LFlock(p) == /\ pc[p] = "lflock"
             /\ IF ~Flock \/ flk = None
                  THEN /\ flk' = IF Flock THEN p ELSE flk
                       /\ Go(p, "lmk")
                  ELSE \/ UNCHANGED <<flk, pc>>
                       \/ GiveUp(p)
             /\ UNCHANGED <<lockAt, lpid, lold, slotAt, shold, sold, tmpIn, got, alive, rd, broke>>

\* mkdir "$lock": made, write the owner; else slot_lock_busy.
LMk(p) == /\ pc[p] = "lmk"
          /\ IF lockAt = None
               THEN /\ lockAt' = p /\ lpid' = [lpid EXCEPT ![p] = None]
                    /\ lold' = [lold EXCEPT ![p] = FALSE] /\ Go(p, "lwpid")
               ELSE Go(p, "lrd") /\ UNCHANGED LockFs
          /\ UNCHANGED <<flk, slotAt, shold, sold, tmpIn, got, alive, rd, broke>>

\* printf start > .lock/start && printf pid > .lock/pid, into whatever dir is there: return 0.
\* No dir (failed): rm, rmdir, close fd 8, return 1.
LWPid(p) == /\ pc[p] = "lwpid"
            /\ IF lockAt # None
                 THEN /\ lpid' = [lpid EXCEPT ![lockAt] = p] /\ lold' = [lold EXCEPT ![lockAt] = FALSE]
                      /\ Go(p, "sweep") /\ UNCHANGED flk
                 ELSE GiveUp(p) /\ UNCHANGED <<lpid, lold>>
            /\ UNCHANGED <<lockAt, slotAt, shold, sold, tmpIn, got, alive, rd, broke>>

\* slot_lock_busy: [[ -d ]] (gone: mkdir again at once); read pid and start.
LRd(p) == /\ pc[p] = "lrd"
          /\ IF lockAt = None
               THEN Go(p, "lmk") /\ UNCHANGED rd
               ELSE rd' = [rd EXCEPT ![p] = lpid[lockAt]] /\ Go(p, "ljudge")
          /\ UNCHANGED <<flk, lockAt, lpid, lold, slotAt, shold, sold, tmpIn, got, alive, broke>>

\* A pid whose process lives: busy. No pid: busy unless the dir at the path is over 1 min old
\* now (no dir: find prints nothing, busy). Else go on to the re-read.
LJudge(p) == /\ pc[p] = "ljudge"
             /\ LET busy == IF rd[p] # None THEN alive[rd[p]]
                            ELSE lockAt = None \/ ~lold[lockAt]
                IN IF busy THEN Busy(p) ELSE Go(p, "lrr") /\ UNCHANGED flk
             /\ UNCHANGED <<lockAt, lpid, lold, slotAt, shold, sold, tmpIn, got, alive, rd, broke>>

\* Re-read pid and start: unchanged goes on to the removal, else busy. No dir reads as no pid.
LRr(p) == /\ pc[p] = "lrr"
          /\ LET now == IF lockAt = None THEN None ELSE lpid[lockAt]
             IN IF now = rd[p] THEN Go(p, "lrm") /\ UNCHANGED flk ELSE Busy(p)
          /\ UNCHANGED <<lockAt, lpid, lold, slotAt, shold, sold, tmpIn, got, alive, rd, broke>>

\* rm -f pid start; rmdir "$lock": whatever dir is at the path now (none: busy); mkdir again.
LRm(p) == /\ pc[p] = "lrm"
          /\ IF lockAt # None
               THEN /\ broke' = (broke \/ alive[lockAt])
                    /\ lockAt' = None /\ Go(p, "lmk") /\ UNCHANGED flk
               ELSE Busy(p) /\ UNCHANGED <<lockAt, broke>>
          /\ UNCHANGED <<lpid, lold, slotAt, shold, sold, tmpIn, got, alive, rd>>

\* ---- slot_try's scan, holding the pool lock -------------------------------------
Live(d) == shold[d] # None /\ alive[shold[d]]
Sweep(p) == /\ pc[p] = "sweep"
            /\ Go(p, IF slotAt # None /\ ~Live(slotAt) /\ (shold[slotAt] # None \/ sold[slotAt])
                       THEN "smv" ELSE "smk")
            /\ UNCHANGED <<flk, lockAt, lpid, lold, slotAt, shold, sold, tmpIn, got, alive, rd, broke>>
\* mv "$d" "$tomb" && rm -rf "$tomb": whatever dir is there goes.
SMv(p) == /\ pc[p] = "smv"
          /\ slotAt' = None /\ Go(p, "smk")
          /\ UNCHANGED <<flk, lockAt, lpid, lold, shold, sold, tmpIn, got, alive, rd, broke>>
\* mkdir "$d": on success write the holder; else no slot (rc 1), unlock.
SMk(p) == /\ pc[p] = "smk"
          /\ IF slotAt = None
               THEN /\ slotAt' = p /\ shold' = [shold EXCEPT ![p] = None]
                    /\ sold' = [sold EXCEPT ![p] = FALSE] /\ Go(p, "swr")
               ELSE Go(p, "ulrd") /\ UNCHANGED SlotFs
          /\ UNCHANGED <<flk, lockAt, lpid, lold, tmpIn, got, alive, rd, broke>>
\* printf ... > "$d/.holder-$pid": fails when no dir is there (lost: scan again).
SWr(p) == /\ pc[p] = "swr"
          /\ tmpIn' = [tmpIn EXCEPT ![p] = slotAt]
          /\ Go(p, IF slotAt = None THEN "sweep" ELSE "sln")
          /\ UNCHANGED <<flk, lockAt, lpid, lold, slotAt, shold, sold, got, alive, rd, broke>>
\* ln "$d/.holder-$pid" "$d/holder": the source must be in the dir there now,
\* and no holder yet. Else lost: scan again.
SLn(p) == /\ pc[p] = "sln"
          /\ IF slotAt # None /\ slotAt = tmpIn[p] /\ shold[slotAt] = None
               THEN /\ shold' = [shold EXCEPT ![slotAt] = p]
                    /\ got' = [got EXCEPT ![p] = TRUE] /\ Go(p, "ulrd")
               ELSE Go(p, "sweep") /\ UNCHANGED <<shold, got>>
          /\ UNCHANGED <<flk, lockAt, lpid, lold, slotAt, sold, tmpIn, alive, rd, broke>>

\* ---- slot_unlock -----------------------------------------------------------------
After(p) == IF got[p] THEN "run" ELSE "wait"
\* .lock's pid and start are this process's?
ULRd(p) == /\ pc[p] = "ulrd"
           /\ Go(p, IF lockAt # None /\ lpid[lockAt] = p THEN "ulrm" ELSE "ulfl")
           /\ UNCHANGED <<flk, lockAt, lpid, lold, slotAt, shold, sold, tmpIn, got, alive, rd, broke>>
\* rm -f pid start; rmdir "$1/.lock"
ULRm(p) == /\ pc[p] = "ulrm"
           /\ lockAt' = None /\ Go(p, "ulfl")
           /\ UNCHANGED <<flk, lpid, lold, slotAt, shold, sold, tmpIn, got, alive, rd, broke>>
\* exec 8>&-: the kernel drops the flock; slot_try returns.
ULFl(p) == /\ pc[p] = "ulfl"
           /\ Unflock(p) /\ Go(p, After(p))
           /\ UNCHANGED <<lockAt, lpid, lold, slotAt, shold, sold, tmpIn, got, alive, rd, broke>>

\* Between slot_try calls (it returned 1, fd 8 closed): the wrapper sleeps and tries again,
\* or its deadline has passed and it exits 75 (its PID is then dead).
Wait(p) == /\ pc[p] = "wait"
           /\ \/ Go(p, "lflock") /\ UNCHANGED alive
              \/ Exit(p)
           /\ UNCHANGED <<flk, lockAt, lpid, lold, slotAt, shold, sold, tmpIn, got, rd, broke>>

\* ---- the command (without fd 8), then slot_release (EXIT trap) ---------------------
Run(p) == /\ pc[p] = "run" /\ Go(p, "srel")
          /\ UNCHANGED <<flk, lockAt, lpid, lold, slotAt, shold, sold, tmpIn, got, alive, rd, broke>>
\* [[ -f "$1/holder" ]]; pid=line 1; [[ "$pid" == "$2" ]]
SRel(p) == /\ pc[p] = "srel"
           /\ IF slotAt # None /\ shold[slotAt] = p THEN Go(p, "srm") /\ UNCHANGED alive
                                                   ELSE Exit(p)
           /\ UNCHANGED <<flk, lockAt, lpid, lold, slotAt, shold, sold, tmpIn, got, rd, broke>>
\* && rm -rf "$1"
SRm(p) == /\ pc[p] = "srm"
          /\ slotAt' = None /\ Exit(p)
          /\ UNCHANGED <<flk, lockAt, lpid, lold, shold, sold, tmpIn, got, rd, broke>>

\* ---- the environment -------------------------------------------------------
\* kill -9: no trap; the kernel drops its flock (nothing it started keeps fd 8), its dirs stay.
Die(p) == /\ Deaths /\ pc[p] \notin {"done", "dead"}
          /\ Go(p, "dead") /\ alive' = [alive EXCEPT ![p] = FALSE] /\ Unflock(p)
          /\ UNCHANGED <<lockAt, lpid, lold, slotAt, shold, sold, tmpIn, got, rd, broke>>
LockOld(d) == /\ lockAt = d /\ lpid[d] = None /\ ~lold[d] /\ (Stall \/ ~alive[d])
              /\ lold' = [lold EXCEPT ![d] = TRUE]
              /\ UNCHANGED <<flk, lockAt, lpid, slotAt, shold, sold, tmpIn, got, alive, pc, rd, broke>>
SlotOld(d) == /\ slotAt = d /\ shold[d] = None /\ ~sold[d] /\ (Stall \/ ~alive[d])
              /\ sold' = [sold EXCEPT ![d] = TRUE]
              /\ UNCHANGED <<flk, lockAt, lpid, lold, slotAt, shold, tmpIn, got, alive, pc, rd, broke>>

Next == \/ \E p \in Procs : \/ LFlock(p) \/ LMk(p) \/ LWPid(p) \/ LRd(p) \/ LJudge(p) \/ LRr(p)
                            \/ LRm(p) \/ Sweep(p) \/ SMv(p) \/ SMk(p) \/ SWr(p) \/ SLn(p)
                            \/ ULRd(p) \/ ULRm(p) \/ ULFl(p) \/ Wait(p) \/ Run(p) \/ SRel(p)
                            \/ SRm(p) \/ Die(p)
        \/ \E d \in Pids : LockOld(d) \/ SlotOld(d)

Spec == Init /\ [][Next]_vars

TypeOK == /\ flk \in Procs \cup {None}
          /\ lockAt \in Pids \cup {None}
          /\ slotAt \in Pids \cup {None}
          /\ lpid \in [Pids -> Pids \cup {None}]
          /\ shold \in [Pids -> Pids \cup {None}]
          /\ tmpIn \in [Procs -> Pids \cup {None}]
          /\ rd \in [Procs -> Pids \cup {None}]
          /\ broke \in BOOLEAN

\* ---- properties --------------------------------------------------------------
LockHeld == {"lwpid", "sweep", "smv", "smk", "swr", "sln", "ulrd", "ulrm"}
\* At most one process between winning the pool lock's mkdir and its slot_unlock.
PoolLockExclusion == Cardinality({p \in Procs : pc[p] \in LockHeld}) <= 1
\* The one slot: at most one wrapper runs its command in it.
SlotExclusion == Cardinality({p \in Procs : pc[p] = "run"}) <= 1
\* A pool lock dir is removed by a waiter only when its maker is dead (never a live holder's).
NoLiveBreak == ~broke

Show(x) == IF x = None THEN "-" ELSE x
Alias == [ pc    |-> pc,
           flock |-> IF flk = None THEN "free" ELSE <<"held by", flk>>,
           lock  |-> IF lockAt = None THEN "absent" ELSE <<"dir of", lockAt, "pid", Show(lpid[lockAt])>>,
           slot  |-> IF slotAt = None THEN "absent" ELSE <<"dir of", slotAt, "holder", Show(shold[slotAt])>>,
           read  |-> [p \in Procs |-> Show(rd[p])],
           alive |-> [p \in Procs |-> alive[p]] ]
=============================================================================
