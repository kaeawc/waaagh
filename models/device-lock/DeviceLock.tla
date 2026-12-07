------------------------------ MODULE DeviceLock ------------------------------
(***************************************************************************)
(* skills/orchestrate/scripts/device-lock.sh: the host's device lock.      *)
(*                                                                         *)
(* The lock is a file, <path>: "<pid> <time> <name>", "token=<T>          *)
(* start=<S>". Every claim and release runs under a guard, the mkdir       *)
(* mutex <path>.guard with a pid file:                                     *)
(*   take_guard: up to 100 times: mkdir guard and write $$ to guard/pid    *)
(*     (set -e is off inside `take_guard || exit 3`, so a failed write is  *)
(*     ignored); else read guard/pid, and if it is non-empty and kill -0   *)
(*     fails, rm -rf guard; else sleep 0.05. Then exit 3.                  *)
(*   drop_guard (EXIT trap, set after take_guard): rm -rf guard.           *)
(* read_lock: -f path, read the file, then live = no when older than       *)
(*   --stale-hours, or the pid (if > 0) fails kill -0, or its start time   *)
(*   differs from the recorded one. A vanished or empty file reads as      *)
(*   fields "" and time 0, so as stale.                                    *)
(* claim: take_guard; read_lock; a live lock of another name: exit 3;      *)
(*   else rm -f path; create path with noclobber (O_EXCL) and write it;    *)
(*   read_lock again: name and pid mine, "claimed", else "lost the race".  *)
(* release (--token T or --name WHO): take_guard; read_lock: no file, "not *)
(*   held"; a --token that differs, refused; --token or the name matches:  *)
(*   rm -f path.                                                           *)
(* check: no guard; read_lock; owned when live and the token (or name) is  *)
(*   the caller's. An agent runs it before its device command ("use").     *)
(*                                                                         *)
(* Each of the N agents claims once, checks, uses the device, releases.    *)
(* Tokens are per claim; names are per agent, or, with SharedName, one     *)
(* name for all (two sessions passing the same --name). --pid is the       *)
(* PID (its long-lived shell, alive at the claim); with NoPid all claims   *)
(* use --no-pid. Each device-lock.sh run has its own PID $$ (the guard's   *)
(* owner). Die kills an agent and the run it is in (kill -9: no trap).     *)
(* Time is a flag: a lock "older than --stale-hours" (LockAging). The      *)
(* 100-try loop is not counted: a waiter may give up at any failed try.    *)
(* Not modelled: record (a guarded read-modify-write of the devices line)  *)
(* and the device probes of check (--avd, --simulator); rm -rf is one step.*)
(***************************************************************************)
EXTENDS Integers, FiniteSets

CONSTANTS
  N,           \* number of agents (3)
  NoPid,       \* claims use --no-pid
  LockAging,   \* may a lock grow older than --stale-hours?
  PidReuse,    \* may a dead PID be taken by an unrelated process?
  RelModes,    \* how agents check and release: a subset of {"token", "name"}
  SharedName,  \* do all agents pass the same --name?
  Deaths,      \* may an agent (and its run) be killed at any step?
  FlockGuard,  \* a candidate fix: the guard is a kernel flock (atomic try-lock, released
               \* when its run's fd closes, death included) instead of the mkdir guard
  GhostGuard,  \* how the guard may start out: a subset of {"absent", "pid"}
  GhostLock    \* how the lock may start out: a subset of {"absent", "pid", "nopid"}

Procs  == 1..N
Ghost  == N + 1               \* an agent (and its claim run) dead before the start
Agents == Procs \cup {Ghost}
SPids  == (Procs \X {"c", "r"}) \cup {<<Ghost, "c">>}  \* a run's $$: claim or release
None   == -1
Reused == -2
NoRun  == <<0, "-">>            \* no run: an empty guard pid file
NoLock == [st |-> "absent", by |-> None, pid |-> None, start |-> None, old |-> FALSE]

VARIABLES
  guard, gpid, gby,   \* <path>.guard exists; its pid file; the run that made it (ghost)
  lk,                 \* the lock file: st absent | empty (created, not yet written) | full
  alive, reused,      \* per agent PID
  salive, sreused,    \* per run PID
  pc, mode,           \* per agent: where it is; token or name
  snap, live, owner,  \* per agent: the lock file it read, its verdict; the guard pid read
  phase,              \* per agent: "c" in its claim run, "r" after
  freedOther,         \* ghost: a release removed the lock of another agent that holds it
  wrongLive           \* ghost: a kill -0 or start-time verdict said "live" for a dead holder

vars == <<guard, gpid, gby, lk, alive, reused, salive, sreused, pc, mode, snap, live,
          owner, phase, freedOther, wrongLive>>

Init ==
  /\ \E g \in GhostGuard :
       /\ guard = (g = "pid")
       /\ gpid = IF g = "pid" THEN <<Ghost, "c">> ELSE NoRun
       /\ gby  = IF g = "pid" THEN <<Ghost, "c">> ELSE NoRun
  /\ \E l \in GhostLock :
       lk = IF l = "absent" THEN NoLock
            ELSE [st |-> "full", by |-> Ghost, pid |-> IF l = "pid" THEN Ghost ELSE 0,
                  start |-> IF l = "pid" THEN Ghost ELSE None, old |-> FALSE]
  /\ alive = [x \in Agents |-> x # Ghost] /\ reused = [x \in Agents |-> FALSE]
  /\ salive = [s \in SPids |-> s[1] # Ghost] /\ sreused = [s \in SPids |-> FALSE]
  /\ pc = [p \in Procs |-> "g_mk"]
  /\ mode \in [Procs -> RelModes]
  /\ snap = [p \in Procs |-> NoLock] /\ live = [p \in Procs |-> FALSE]
  /\ owner = [p \in Procs |-> NoRun]
  /\ phase = [p \in Procs |-> "c"]
  /\ freedOther = FALSE /\ wrongLive = FALSE

Go(p, l) == pc' = [pc EXCEPT ![p] = l]
StartOf(x) == IF reused[x] THEN Reused ELSE IF alive[x] THEN x ELSE None
MyRun(p) == <<p, phase[p]>>          \* the $$ of the run the agent is in
Name(x)  == IF x \in Procs /\ SharedName THEN 1 ELSE x   \* the --name a claim wrote
MyPid(p) == IF NoPid THEN 0 ELSE p                     \* the pid a claim writes
KeepG  == UNCHANGED <<guard, gpid, gby>>
KeepE  == UNCHANGED <<alive, reused, salive, sreused>>
KeepR  == UNCHANGED <<mode, snap, live, owner, freedOther, phase, wrongLive>>
Set(f, p, v) == [f EXCEPT ![p] = v]
\* The run ends normally (exit runs the EXIT trap, modelled by the caller).
EndRun(p) == salive' = Set(salive, MyRun(p), FALSE)

\* The agents that hold the device: from "claimed" until their release starts.
Holding == {"cs", "k_f", "k_rd", "k_kill", "k_start", "k_dec", "use"}

\* ---- take_guard -------------------------------------------------------------
AfterGuard(p) == IF phase[p] = "c" THEN "c_f" ELSE "r_f"
\* The 100 tries ran out: exit 3, before the trap is set. A claim gives up; a
\* release leaves the lock.
GiveUp(p) == /\ Go(p, "done") /\ EndRun(p)
             /\ UNCHANGED <<alive, reused, sreused>>
Retry(p) == Go(p, "g_mk") /\ KeepE
GMk(p) == /\ pc[p] = "g_mk"
          /\ IF ~guard
               THEN /\ guard' = TRUE /\ gby' = MyRun(p) /\ KeepE
                    /\ IF FlockGuard THEN gpid' = MyRun(p) /\ Go(p, AfterGuard(p))
                                     ELSE gpid' = NoRun /\ Go(p, "g_w")
               ELSE IF FlockGuard THEN GiveUp(p) /\ KeepG   \* waiting is a stutter
               ELSE Go(p, "g_rd") /\ KeepG /\ KeepE
          /\ UNCHANGED lk /\ KeepR
\* echo $$ > guard/pid: a failed write is ignored; it lands in whatever guard is there.
GW(p) == /\ pc[p] = "g_w"
         /\ IF guard THEN gpid' = MyRun(p) ELSE UNCHANGED gpid
         /\ Go(p, AfterGuard(p))
         /\ UNCHANGED <<guard, gby, lk>> /\ KeepE /\ KeepR
GRd(p) == /\ pc[p] = "g_rd"
          /\ IF guard /\ gpid # NoRun
               THEN Go(p, "g_kill") /\ owner' = Set(owner, p, gpid) /\ KeepE
               ELSE (Retry(p) \/ GiveUp(p)) /\ owner' = Set(owner, p, NoRun)
          /\ KeepG /\ UNCHANGED lk /\ UNCHANGED <<mode, snap, live, freedOther, phase, wrongLive>>
GKill(p) == /\ pc[p] = "g_kill"
            /\ IF ~salive[owner[p]] /\ ~sreused[owner[p]]
                 THEN Go(p, "g_rm") /\ KeepE
                 ELSE Retry(p) \/ GiveUp(p)
            /\ owner' = Set(owner, p, NoRun)   \* used; cleared to keep the state space small
            /\ KeepG /\ UNCHANGED lk /\ UNCHANGED <<mode, snap, live, freedOther, phase, wrongLive>>
\* rm -rf guard: whatever guard is there now.
GRm(p) == /\ pc[p] = "g_rm"
          /\ guard' = FALSE /\ gpid' = NoRun /\ UNCHANGED gby /\ Go(p, "g_mk")
          /\ UNCHANGED lk /\ KeepE /\ KeepR
\* drop_guard (the EXIT trap): rm -rf guard, then the run ends.
Drop(p, from, to) ==
  /\ pc[p] = from
  /\ IF FlockGuard /\ gpid # MyRun(p) THEN UNCHANGED <<guard, gpid>>   \* closing my fd only
                                     ELSE guard' = FALSE /\ gpid' = NoRun
  /\ UNCHANGED gby
  /\ Go(p, to) /\ EndRun(p) /\ UNCHANGED <<alive, reused, sreused>>
  /\ UNCHANGED lk /\ UNCHANGED <<mode, snap, live, owner, freedOther, wrongLive>>
  /\ phase' = IF to = "cs" THEN Set(phase, p, "r") ELSE phase

\* ---- read_lock --------------------------------------------------------------
\* [[ -f path ]]
TestF(p, from, yes, no) ==
  /\ pc[p] = from /\ Go(p, IF lk.st = "absent" THEN no ELSE yes)
  /\ KeepG /\ UNCHANGED lk /\ KeepE /\ KeepR
\* { read ...; } < path: a vanished or still-empty file gives empty fields.
Snap == IF lk.st = "full" THEN lk ELSE [NoLock EXCEPT !.st = "empty"]
\* The liveness steps: age, then kill -0 pid (pid > 0), then its start time.
ReadLive(p, from, kill, done) ==
  /\ pc[p] = from
  /\ snap' = Set(snap, p, Snap)
  /\ IF Snap.st # "full" \/ Snap.old
       THEN live' = Set(live, p, FALSE) /\ Go(p, done)
       ELSE IF Snap.pid = 0 THEN live' = Set(live, p, TRUE) /\ Go(p, done)
       ELSE Go(p, kill) /\ UNCHANGED live
  /\ KeepG /\ UNCHANGED lk /\ KeepE /\ UNCHANGED <<mode, owner, freedOther, phase, wrongLive>>
Kill(p, from, start, done) ==
  /\ pc[p] = from
  /\ LET x == snap[p].pid IN
       IF ~alive[x] /\ ~reused[x] THEN live' = Set(live, p, FALSE) /\ Go(p, done)
       ELSE IF snap[p].start = None THEN live' = Set(live, p, TRUE) /\ Go(p, done)
       ELSE Go(p, start) /\ UNCHANGED live
  /\ wrongLive' = (wrongLive \/ (live'[p] /\ pc'[p] = done /\ ~alive[snap[p].by]))
  /\ KeepG /\ UNCHANGED lk /\ KeepE /\ UNCHANGED <<mode, snap, owner, freedOther, phase>>
StartCmp(p, from, done) ==
  /\ pc[p] = from
  /\ live' = Set(live, p, StartOf(snap[p].pid) = snap[p].start) /\ Go(p, done)
  /\ wrongLive' = (wrongLive \/ (live'[p] /\ ~alive[snap[p].by]))
  /\ KeepG /\ UNCHANGED lk /\ KeepE /\ UNCHANGED <<mode, snap, owner, freedOther, phase>>

\* After a verdict: the read and verdict are no longer used (kept small).
Forget(p) == /\ snap' = Set(snap, p, NoLock) /\ live' = Set(live, p, FALSE)
             /\ KeepG /\ UNCHANGED lk /\ KeepE /\ UNCHANGED <<mode, owner, freedOther, phase, wrongLive>>

\* ---- claim ------------------------------------------------------------------
CF(p)     == TestF(p, "c_f", "c_rd", "c_create")
CRd(p)    == ReadLive(p, "c_rd", "c_kill", "c_dec")
CKill(p)  == Kill(p, "c_kill", "c_start", "c_dec")
CStart(p) == StartCmp(p, "c_start", "c_dec")
\* A live lock of another name: exit 3. Else rm -f path.
CDec(p) == /\ pc[p] = "c_dec"
           /\ Go(p, IF live[p] /\ Name(snap[p].by) # Name(p) THEN "c_drop_no" ELSE "c_rm")
           /\ Forget(p)
CRm(p) == /\ pc[p] = "c_rm" /\ lk' = NoLock /\ Go(p, "c_create")
          /\ KeepG /\ KeepE /\ KeepR
\* (set -o noclobber; printf ... > path): O_EXCL create, then the write.
CCreate(p) == /\ pc[p] = "c_create"
              /\ IF lk.st = "absent"
                   THEN /\ lk' = [st |-> "empty", by |-> p, pid |-> MyPid(p),
                                  start |-> IF NoPid THEN None ELSE StartOf(p), old |-> FALSE]
                        /\ Go(p, "c_write")
                   ELSE Go(p, "c_drop_no") /\ UNCHANGED lk
              /\ KeepG /\ KeepE /\ KeepR
\* The write goes to the file this run created, even if it was unlinked.
CWrite(p) == /\ pc[p] = "c_write"
             /\ IF lk.st = "empty" /\ lk.by = p THEN lk' = [lk EXCEPT !.st = "full"]
                                               ELSE UNCHANGED lk
             /\ Go(p, "c_vf") /\ KeepG /\ KeepE /\ KeepR
CVf(p) == TestF(p, "c_vf", "c_vrd", "c_drop_no")
\* read_lock && name and pid mine: "claimed", else "lost the race".
CVrd(p) == /\ pc[p] = "c_vrd"
           /\ Go(p, IF Snap.st = "full" /\ Name(Snap.by) = Name(p) /\ Snap.pid = MyPid(p)
                     THEN "c_drop_ok" ELSE "c_drop_no")
           /\ KeepG /\ UNCHANGED lk /\ KeepE /\ KeepR
CDropOk(p) == Drop(p, "c_drop_ok", "cs")
CDropNo(p) == Drop(p, "c_drop_no", "done")

\* ---- check, then the device command ------------------------------------------
Leave(p) == /\ pc[p] = "cs" /\ Go(p, "k_f")
            /\ KeepG /\ UNCHANGED lk /\ KeepE /\ KeepR
KF(p)     == TestF(p, "k_f", "k_rd", "k_no")
KRd(p)    == ReadLive(p, "k_rd", "k_kill", "k_dec")
KKill(p)  == Kill(p, "k_kill", "k_start", "k_dec")
KStart(p) == StartCmp(p, "k_start", "k_dec")
\* The lock's token (one per claim) or name is mine.
Mine(p, s) == IF mode[p] = "token" THEN s.by = p ELSE Name(s.by) = Name(p)
\* owned: live, and the token (or, by name, the name) is mine; else exit 4.
KDec(p) == /\ pc[p] = "k_dec"
           /\ Go(p, IF live[p] /\ Mine(p, snap[p]) THEN "use" ELSE "k_no")
           /\ Forget(p)
\* After the command, or after "not owned", the agent releases.
Use(p) == /\ pc[p] \in {"use", "k_no"} /\ Go(p, "g_mk")
          /\ KeepG /\ UNCHANGED lk /\ KeepE /\ KeepR

\* ---- release ----------------------------------------------------------------
RF(p) == TestF(p, "r_f", "r_rd", "r_drop")
\* A --token that differs: refused. --token, or the name matches: rm -f path.
RRd(p) == /\ pc[p] = "r_rd"
          /\ Go(p, IF Snap.st = "full" /\ Mine(p, Snap) THEN "r_rm" ELSE "r_drop")
          /\ KeepG /\ UNCHANGED lk /\ KeepE /\ KeepR
RRm(p) == /\ pc[p] = "r_rm"
          /\ lk' = NoLock
          /\ freedOther' = (freedOther \/ (lk.by \in Procs \ {p} /\ pc[lk.by] \in Holding))
          /\ Go(p, "r_drop")
          /\ KeepG /\ KeepE /\ UNCHANGED <<mode, snap, live, owner, phase, wrongLive>>
RDrop(p) == Drop(p, "r_drop", "done")

\* ---- the environment -------------------------------------------------------
Die(p) == /\ Deaths /\ pc[p] \notin {"done", "dead"}
          /\ pc' = Set(pc, p, "dead") /\ alive' = Set(alive, p, FALSE)
          /\ salive' = [s \in SPids |-> IF s[1] = p THEN FALSE ELSE salive[s]]
          /\ IF FlockGuard /\ guard /\ gpid[1] = p   \* the kernel drops a dead run's flock
               THEN guard' = FALSE /\ gpid' = NoRun ELSE UNCHANGED <<guard, gpid>>
          /\ UNCHANGED gby /\ UNCHANGED <<lk, reused, sreused>> /\ KeepR
ReuseAgent(x) == /\ PidReuse /\ ~alive[x] /\ ~reused[x] /\ reused' = Set(reused, x, TRUE)
                 /\ KeepG /\ UNCHANGED <<lk, alive, salive, sreused, pc>> /\ KeepR
ReuseRun(s) == /\ PidReuse /\ ~salive[s] /\ ~sreused[s] /\ sreused' = Set(sreused, s, TRUE)
               /\ KeepG /\ UNCHANGED <<lk, alive, reused, salive, pc>> /\ KeepR
LockAges == /\ LockAging /\ lk.st = "full" /\ ~lk.old /\ lk' = [lk EXCEPT !.old = TRUE]
            /\ KeepG /\ KeepE /\ UNCHANGED pc /\ KeepR

Step(p) == \/ GMk(p) \/ GW(p) \/ GRd(p) \/ GKill(p) \/ GRm(p)
           \/ CF(p) \/ CRd(p) \/ CKill(p) \/ CStart(p) \/ CDec(p) \/ CRm(p)
           \/ CCreate(p) \/ CWrite(p) \/ CVf(p) \/ CVrd(p) \/ CDropOk(p) \/ CDropNo(p)
           \/ Leave(p) \/ KF(p) \/ KRd(p) \/ KKill(p) \/ KStart(p) \/ KDec(p) \/ Use(p)
           \/ RF(p) \/ RRd(p) \/ RRm(p) \/ RDrop(p)

Next == \/ \E p \in Procs : Step(p) \/ Die(p)
        \/ \E x \in Agents : ReuseAgent(x)
        \/ \E s \in SPids : ReuseRun(s)
        \/ LockAges

Spec == Init /\ [][Next]_vars

TypeOK == /\ guard \in BOOLEAN
          /\ lk.st \in {"absent", "empty", "full"}

\* ---- properties --------------------------------------------------------------
MutualExclusion == Cardinality({p \in Procs : pc[p] \in Holding}) <= 1
\* At most one agent runs a device command that its check just allowed.
UseExclusion == Cardinality({p \in Procs : pc[p] = "use"}) <= 1
\* A release (by token or by name) never removes the lock of another agent
\* that holds it (its claim said "claimed" and its release has not started).
NoForeignRelease == ~freedOther
\* Bounded proxies for "a dead holder is eventually reclaimable":
\* no read_lock verdict (its kill -0 and start-time steps, as the script runs
\* them) ever calls the lock of a dead agent live, so a claim can reclaim it.
\* (A --no-pid lock has no such steps: it is live until --stale-hours, by
\* design, and is not covered.) ...
DeadHolderReclaimable == ~wrongLive
\* ... and a guard left by a dead run can be broken: its pid file names a
\* PID that fails kill -0.
DeadGuardBreakable ==
  (guard /\ ~salive[gby] /\ (gpid = NoRun \/ ~salive[gpid])) =>
     (gpid # NoRun /\ ~sreused[gpid])

Show(x) == IF x = None THEN "-" ELSE x
Alias == [ pc    |-> pc,
           guard |-> IF ~guard THEN "absent" ELSE IF gpid = NoRun THEN "no pid"
                     ELSE <<"pid of", gpid[1], IF gpid[2] = "c" THEN "claim" ELSE "release">>,
           lock  |-> IF lk.st = "absent" THEN "absent"
                     ELSE <<lk.st, "of", lk.by, IF lk.old THEN "old" ELSE "fresh">>,
           alive |-> alive ]
=============================================================================
