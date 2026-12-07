------------------------------ MODULE DeviceLock ------------------------------
(***************************************************************************)
(* skills/orchestrate/scripts/device-lock.sh: the host's device lock.      *)
(*                                                                         *)
(* The lock is a file, <path>: "<pid> <time> <name>", "token=<T>          *)
(* start=<S>". Every claim and release runs under a guard.                 *)
(*                                                                         *)
(* The script before #503 ("old"; every agent with FlockGuard = FALSE, the *)
(* agents in Old with FlockGuard = TRUE): the guard is the mkdir mutex     *)
(* <path>.guard with a pid file:                                           *)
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
(* The fix of #503 ("new"; FlockGuard = TRUE, agents not in Old):          *)
(*   take_guard: a kernel flock on <path>.flock (fl; polled: a waiter may  *)
(*     give up, exit 3), then, holding it, the old guard dir as old copies *)
(*     expect: mkdir; write guard/start (its start time); write guard/pid  *)
(*     ($$); read both back (mine, else try again). When the mkdir fails:  *)
(*     read pid and start; no pid: wait until the dir is 10 s old (gold),  *)
(*     then rm start and rmdir (which fails if a pid landed); a pid whose  *)
(*     holder is alive (kill -0 or ps -p, and the start time, when there   *)
(*     is one, matches): wait; else re-read pid and start, and if still    *)
(*     the ones judged, rm pid and start and rmdir.                        *)
(*   drop_guard (EXIT trap): remove the dir only if pid and start are its  *)
(*     own; the flock goes when the run ends, normally or by death.        *)
(*   read_lock: an empty or partly written file (or one that vanished      *)
(*     between -f and the read) is live until it is 10 s old (lk.old).     *)
(*   claim: a judged-stale lock is removed only if the file still reads    *)
(*     as judged (else "lost the race"); the new lock is written whole to  *)
(*     a temp file and linked into place (link(2): only if absent); the    *)
(*     read-back also compares the token.                                  *)
(*   release: as before, but removes the file only if it still reads as    *)
(*     judged.                                                             *)
(* The 10 s ages are environment steps, allowed only once no live run is   *)
(* between its mkdir and its pid write (GuardAges) or between its create   *)
(* and its write of the lock (EmptyAges): a run does each in microseconds. *)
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
(* and the device probes of check (--avd, --simulator); rm -rf is one      *)
(* step, and so are the new script's "re-read, then rm pid, start, rmdir"  *)
(* and drop_guard's "read back, then remove".                              *)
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
  FlockGuard,  \* the fix of #503: agents not in Old run the new script
  Old,         \* with FlockGuard, the agents that run the old script (mixed versions)
  GhostGuard,  \* how the guard dir may start out: a subset of
               \* {"absent", "pid" (an old run's), "nopid" (killed before its pid write),
               \*  "new" (a new run's: pid and start)}
  GhostLock    \* how the lock may start out: a subset of {"absent", "pid", "nopid", "empty"}

Procs  == 1..N
Ghost  == N + 1               \* an agent (and its claim run) dead before the start
Agents == Procs \cup {Ghost}
SPids  == (Procs \X {"c", "r"}) \cup {<<Ghost, "c">>}  \* a run's $$: claim or release
None   == -1
Reused == -2
NoRun  == <<0, "-">>            \* no run: an empty guard pid (or start) file
NoLock == [st |-> "absent", by |-> None, pid |-> None, start |-> None, old |-> FALSE]
GhostRun == <<Ghost, "c">>

VARIABLES
  guard, gpid, gby,   \* <path>.guard exists; its pid file; the run that made it
  gstart,             \* its start file: the run whose start time it holds (new script)
  gold,               \* a pid-less guard is over 10 s old
  fl,                 \* the run holding the flock on <path>.flock (new script)
  lk,                 \* the lock file: st absent | empty (created, not yet written) | full
  alive, reused,      \* per agent PID
  salive, sreused,    \* per run PID
  pc, mode,           \* per agent: where it is; token or name
  snap, live,         \* per agent: the lock file it read, its verdict
  owner, ostart,      \* per agent: the guard pid (and start) it read
  phase,              \* per agent: "c" in its claim run, "r" after
  freedOther,         \* ghost: a release removed the lock of another agent that holds it
  wrongLive           \* ghost: a kill -0 or start-time verdict said "live" for a dead holder

vars == <<guard, gpid, gby, gstart, gold, fl, lk, alive, reused, salive, sreused, pc, mode,
          snap, live, owner, ostart, phase, freedOther, wrongLive>>

New(p) == FlockGuard /\ p \notin Old

Init ==
  /\ \E g \in GhostGuard :
       /\ guard  = (g # "absent")
       /\ gpid   = IF g \in {"pid", "new"} THEN GhostRun ELSE NoRun
       /\ gby    = IF g = "absent" THEN NoRun ELSE GhostRun
       /\ gstart = IF g = "new" THEN GhostRun ELSE NoRun
  /\ gold = FALSE /\ fl = NoRun
  /\ \E l \in GhostLock :
       lk = IF l = "absent" THEN NoLock
            ELSE [st |-> IF l = "empty" THEN "empty" ELSE "full", by |-> Ghost,
                  pid |-> IF l = "nopid" THEN 0 ELSE Ghost,
                  start |-> IF l = "nopid" THEN None ELSE Ghost, old |-> FALSE]
  /\ alive = [x \in Agents |-> x # Ghost] /\ reused = [x \in Agents |-> FALSE]
  /\ salive = [s \in SPids |-> s[1] # Ghost] /\ sreused = [s \in SPids |-> FALSE]
  /\ pc = [p \in Procs |-> "g_mk"]
  /\ mode \in [Procs -> RelModes]
  /\ snap = [p \in Procs |-> NoLock] /\ live = [p \in Procs |-> FALSE]
  /\ owner = [p \in Procs |-> NoRun] /\ ostart = [p \in Procs |-> NoRun]
  /\ phase = [p \in Procs |-> "c"]
  /\ freedOther = FALSE /\ wrongLive = FALSE

Go(p, l) == pc' = [pc EXCEPT ![p] = l]
StartOf(x) == IF reused[x] THEN Reused ELSE IF alive[x] THEN x ELSE None
MyRun(p) == <<p, phase[p]>>          \* the $$ of the run the agent is in
Name(x)  == IF x \in Procs /\ SharedName THEN 1 ELSE x   \* the --name a claim wrote
MyPid(p) == IF NoPid THEN 0 ELSE p                     \* the pid a claim writes
KeepD  == UNCHANGED <<guard, gpid, gby, gstart, gold>>
KeepG  == KeepD /\ UNCHANGED fl
KeepE  == UNCHANGED <<alive, reused, salive, sreused>>
KeepR  == UNCHANGED <<mode, snap, live, owner, ostart, freedOther, phase, wrongLive>>
Set(f, p, v) == [f EXCEPT ![p] = v]
\* The run ends normally (exit runs the EXIT trap, modelled by the caller); the kernel drops
\* its flock.
EndRun(p) == /\ salive' = Set(salive, MyRun(p), FALSE)
             /\ fl' = IF fl = MyRun(p) THEN NoRun ELSE fl
NoGuardDir == guard' = FALSE /\ gpid' = NoRun /\ gstart' = NoRun /\ gold' = FALSE

\* The agents that hold the device: from "claimed" until their release starts.
Holding == {"cs", "k_f", "k_rd", "k_kill", "k_start", "k_dec", "use"}
\* The agents inside the guard (between take_guard and drop_guard).
Guarded == {"c_f", "c_rd", "c_kill", "c_start", "c_dec", "c_chk", "c_rm", "c_create",
            "c_write", "c_vf", "c_vrd", "c_drop_ok", "c_drop_no",
            "r_f", "r_rd", "r_chk", "r_rm", "r_drop"}

\* ---- take_guard, old script -------------------------------------------------
AfterGuard(p) == IF phase[p] = "c" THEN "c_f" ELSE "r_f"
\* The tries ran out: exit 3, before the trap is set. A claim gives up; a
\* release leaves the lock.
GiveUp(p) == /\ Go(p, "done") /\ EndRun(p)
             /\ UNCHANGED <<alive, reused, sreused>>
Retry(p) == Go(p, "g_mk") /\ KeepE /\ UNCHANGED fl
GMk(p) == /\ pc[p] = "g_mk" /\ ~New(p)
          /\ IF ~guard
               THEN /\ guard' = TRUE /\ gby' = MyRun(p) /\ gpid' = NoRun /\ gstart' = NoRun
                    /\ gold' = FALSE /\ Go(p, "g_w") /\ KeepE /\ UNCHANGED fl
               ELSE Go(p, "g_rd") /\ KeepG /\ KeepE
          /\ UNCHANGED lk /\ KeepR
\* echo $$ > guard/pid: a failed write is ignored; it lands in whatever guard is there.
GW(p) == /\ pc[p] = "g_w"
         /\ IF guard THEN gpid' = MyRun(p) ELSE UNCHANGED gpid
         /\ Go(p, AfterGuard(p))
         /\ UNCHANGED <<guard, gby, gstart, gold, fl, lk>> /\ KeepE /\ KeepR
GRd(p) == /\ pc[p] = "g_rd"
          /\ IF guard /\ gpid # NoRun
               THEN Go(p, "g_kill") /\ owner' = Set(owner, p, gpid) /\ KeepE /\ UNCHANGED fl
               ELSE (Retry(p) \/ GiveUp(p)) /\ owner' = Set(owner, p, NoRun)
          /\ KeepD /\ UNCHANGED lk
          /\ UNCHANGED <<mode, snap, live, ostart, freedOther, phase, wrongLive>>
GKill(p) == /\ pc[p] = "g_kill"
            /\ IF ~salive[owner[p]] /\ ~sreused[owner[p]]
                 THEN Go(p, "g_rm") /\ KeepE /\ UNCHANGED fl
                 ELSE Retry(p) \/ GiveUp(p)
            /\ owner' = Set(owner, p, NoRun)   \* used; cleared to keep the state space small
            /\ KeepD /\ UNCHANGED lk
            /\ UNCHANGED <<mode, snap, live, ostart, freedOther, phase, wrongLive>>
\* rm -rf guard: whatever guard is there now.
GRm(p) == /\ pc[p] = "g_rm"
          /\ NoGuardDir /\ UNCHANGED <<gby, fl>> /\ Go(p, "g_mk")
          /\ UNCHANGED lk /\ KeepE /\ KeepR

\* ---- take_guard, new script -------------------------------------------------
\* Waiting: try again, or the polls ran out (exit 3; the kernel drops the flock).
NWait(p) == (Go(p, "n_mk") /\ KeepE /\ UNCHANGED fl) \/ GiveUp(p)
\* perl flock(LOCK_EX|LOCK_NB) on fd 9; busy is a stutter, or the wait runs out.
NFlock(p) == /\ pc[p] = "g_mk" /\ New(p)
             /\ IF fl = NoRun THEN fl' = MyRun(p) /\ Go(p, "n_mk") /\ KeepE ELSE GiveUp(p)
             /\ KeepD /\ UNCHANGED lk /\ KeepR
NMk(p) == /\ pc[p] = "n_mk"
          /\ IF ~guard
               THEN /\ guard' = TRUE /\ gby' = MyRun(p) /\ gpid' = NoRun /\ gstart' = NoRun
                    /\ gold' = FALSE /\ Go(p, "n_st")
               ELSE KeepD /\ Go(p, "n_rd")
          /\ UNCHANGED <<fl, lk>> /\ KeepE /\ KeepR
\* printf start > guard/start, then printf $$ > guard/pid: a failed write tries again.
NSt(p) == /\ pc[p] = "n_st"
          /\ IF guard THEN gstart' = MyRun(p) /\ Go(p, "n_pid") ELSE UNCHANGED gstart /\ Go(p, "n_mk")
          /\ UNCHANGED <<guard, gpid, gby, gold, fl, lk>> /\ KeepE /\ KeepR
NPid(p) == /\ pc[p] = "n_pid"
           /\ IF guard THEN gpid' = MyRun(p) /\ Go(p, "n_ver") ELSE UNCHANGED gpid /\ Go(p, "n_mk")
           /\ UNCHANGED <<guard, gby, gstart, gold, fl, lk>> /\ KeepE /\ KeepR
\* own_guard: pid and start read back as mine.
NVer(p) == /\ pc[p] = "n_ver"
           /\ Go(p, IF guard /\ gpid = MyRun(p) /\ gstart = MyRun(p) THEN AfterGuard(p) ELSE "n_mk")
           /\ KeepG /\ UNCHANGED lk /\ KeepE /\ KeepR
\* guard_busy: read pid and start.
NRd(p) == /\ pc[p] = "n_rd"
          /\ IF ~guard THEN Go(p, "n_mk") /\ KeepE /\ UNCHANGED fl /\ UNCHANGED <<owner, ostart>>
             ELSE IF gpid = NoRun
               THEN IF gold THEN Go(p, "n_rm0") /\ KeepE /\ UNCHANGED fl /\ UNCHANGED <<owner, ostart>>
                    ELSE NWait(p) /\ UNCHANGED <<owner, ostart>>
             ELSE /\ owner' = Set(owner, p, gpid) /\ ostart' = Set(ostart, p, gstart)
                  /\ Go(p, "n_kill") /\ KeepE /\ UNCHANGED fl
          /\ KeepD /\ UNCHANGED lk /\ UNCHANGED <<mode, snap, live, freedOther, phase, wrongLive>>
\* holder_alive: kill -0 (or ps -p) passes for a live or a reused PID; a recorded start
\* time must then match: the same run, alive and not reused.
HolderAlive(o, s) == /\ salive[o] \/ sreused[o]
                     /\ s = NoRun \/ (s = o /\ salive[o] /\ ~sreused[o])
NKill(p) == /\ pc[p] = "n_kill"
            /\ IF HolderAlive(owner[p], ostart[p])
                 THEN NWait(p) /\ owner' = Set(owner, p, NoRun) /\ ostart' = Set(ostart, p, NoRun)
                 ELSE Go(p, "n_chk") /\ KeepE /\ UNCHANGED <<fl, owner, ostart>>
            /\ KeepD /\ UNCHANGED lk /\ UNCHANGED <<mode, snap, live, freedOther, phase, wrongLive>>
\* Re-read pid and start: still the ones judged dead?
NChk(p) == /\ pc[p] = "n_chk"
           /\ Go(p, IF guard /\ gpid = owner[p] /\ gstart = ostart[p] THEN "n_rm" ELSE "n_mk")
           /\ owner' = Set(owner, p, NoRun) /\ ostart' = Set(ostart, p, NoRun)
           /\ KeepG /\ UNCHANGED lk /\ KeepE
           /\ UNCHANGED <<mode, snap, live, freedOther, phase, wrongLive>>
\* rm -f pid start; rmdir: whatever pid is there now.
NRm(p) == /\ pc[p] = "n_rm"
          /\ NoGuardDir /\ UNCHANGED <<gby, fl>> /\ Go(p, "n_mk")
          /\ UNCHANGED lk /\ KeepE /\ KeepR
\* A pid-less guard over 10 s old: rm -f start; rmdir, which fails if a pid file is there.
NRm0(p) == /\ pc[p] = "n_rm0"
           /\ IF guard /\ gpid = NoRun THEN NoGuardDir ELSE UNCHANGED <<guard, gpid, gstart, gold>>
           /\ UNCHANGED <<gby, fl>> /\ Go(p, "n_mk")
           /\ UNCHANGED lk /\ KeepE /\ KeepR

\* ---- drop_guard (the EXIT trap), then the run ends ----------------------------
\* Old: rm -rf guard. New: remove it only while pid and start are mine.
Drop(p, from, to) ==
  /\ pc[p] = from
  /\ IF ~New(p) \/ (guard /\ gpid = MyRun(p) /\ gstart = MyRun(p))
       THEN NoGuardDir ELSE UNCHANGED <<guard, gpid, gstart, gold>>
  /\ UNCHANGED gby
  /\ Go(p, to) /\ EndRun(p) /\ UNCHANGED <<alive, reused, sreused>>
  /\ UNCHANGED lk /\ UNCHANGED <<mode, snap, live, owner, ostart, freedOther, wrongLive>>
  /\ phase' = IF to = "cs" THEN Set(phase, p, "r") ELSE phase

\* ---- read_lock --------------------------------------------------------------
\* [[ -f path ]]
TestF(p, from, yes, no) ==
  /\ pc[p] = from /\ Go(p, IF lk.st = "absent" THEN no ELSE yes)
  /\ KeepG /\ UNCHANGED lk /\ KeepE /\ KeepR
\* { read ...; } < path: a vanished or still-empty file gives empty fields.
Snap == IF lk.st = "full" THEN lk ELSE [NoLock EXCEPT !.st = "empty"]
\* An empty (or vanished) file: old, stale; new, live until 10 s old.
EmptyLive(p) == New(p) /\ ~(lk.st = "empty" /\ lk.old)
\* The liveness steps: age, then kill -0 pid (pid > 0), then its start time.
ReadLive(p, from, kill, done) ==
  /\ pc[p] = from
  /\ snap' = Set(snap, p, Snap)
  /\ IF Snap.st # "full" THEN live' = Set(live, p, EmptyLive(p)) /\ Go(p, done)
     ELSE IF Snap.old THEN live' = Set(live, p, FALSE) /\ Go(p, done)
     ELSE IF Snap.pid = 0 THEN live' = Set(live, p, TRUE) /\ Go(p, done)
     ELSE Go(p, kill) /\ UNCHANGED live
  /\ KeepG /\ UNCHANGED lk /\ KeepE /\ UNCHANGED <<mode, owner, ostart, freedOther, phase, wrongLive>>
Kill(p, from, start, done) ==
  /\ pc[p] = from
  /\ LET x == snap[p].pid IN
       IF ~alive[x] /\ ~reused[x] THEN live' = Set(live, p, FALSE) /\ Go(p, done)
       ELSE IF snap[p].start = None THEN live' = Set(live, p, TRUE) /\ Go(p, done)
       ELSE Go(p, start) /\ UNCHANGED live
  /\ wrongLive' = (wrongLive \/ (live'[p] /\ pc'[p] = done /\ ~alive[snap[p].by]))
  /\ KeepG /\ UNCHANGED lk /\ KeepE /\ UNCHANGED <<mode, snap, owner, ostart, freedOther, phase>>
StartCmp(p, from, done) ==
  /\ pc[p] = from
  /\ live' = Set(live, p, StartOf(snap[p].pid) = snap[p].start) /\ Go(p, done)
  /\ wrongLive' = (wrongLive \/ (live'[p] /\ ~alive[snap[p].by]))
  /\ KeepG /\ UNCHANGED lk /\ KeepE /\ UNCHANGED <<mode, snap, owner, ostart, freedOther, phase>>

\* After a verdict: the read and verdict are no longer used (kept small).
Forget(p) == /\ snap' = Set(snap, p, NoLock) /\ live' = Set(live, p, FALSE)
             /\ KeepG /\ UNCHANGED lk /\ KeepE
             /\ UNCHANGED <<mode, owner, ostart, freedOther, phase, wrongLive>>
\* What the file reads as: a full lock's content is its claim's (one token per claim).
View(l) == IF l.st = "full" THEN <<"full", l.by>> ELSE <<l.st>>

\* ---- claim ------------------------------------------------------------------
CF(p)     == TestF(p, "c_f", "c_rd", "c_create")
CRd(p)    == ReadLive(p, "c_rd", "c_kill", "c_dec")
CKill(p)  == Kill(p, "c_kill", "c_start", "c_dec")
CStart(p) == StartCmp(p, "c_start", "c_dec")
\* A live lock of another name: exit 3. Else rm -f path (new: if it still reads as judged).
CDec(p) == /\ pc[p] = "c_dec"
           /\ IF live[p] /\ Name(snap[p].by) # Name(p) THEN Go(p, "c_drop_no") /\ Forget(p)
              ELSE IF New(p) THEN Go(p, "c_chk") /\ live' = Set(live, p, FALSE) /\ KeepG
                                  /\ UNCHANGED <<lk, snap>> /\ KeepE
                                  /\ UNCHANGED <<mode, owner, ostart, freedOther, phase, wrongLive>>
              ELSE Go(p, "c_rm") /\ Forget(p)
CChk(p) == /\ pc[p] = "c_chk"
           /\ Go(p, IF lk.st # "absent" /\ View(lk) = View(snap[p]) THEN "c_rm" ELSE "c_drop_no")
           /\ Forget(p)
CRm(p) == /\ pc[p] = "c_rm" /\ lk' = NoLock /\ Go(p, "c_create")
          /\ KeepG /\ KeepE /\ KeepR
\* Old: (set -o noclobber; printf ... > path): O_EXCL create, then the write.
\* New: the whole lock in a temp file, then link(2) into place if absent.
CCreate(p) == /\ pc[p] = "c_create"
              /\ IF lk.st = "absent"
                   THEN /\ lk' = [st |-> IF New(p) THEN "full" ELSE "empty", by |-> p,
                                  pid |-> MyPid(p),
                                  start |-> IF NoPid THEN None ELSE StartOf(p), old |-> FALSE]
                        /\ Go(p, IF New(p) THEN "c_vf" ELSE "c_write")
                   ELSE Go(p, "c_drop_no") /\ UNCHANGED lk
              /\ KeepG /\ KeepE /\ KeepR
\* The write goes to the file this run created, even if it was unlinked.
CWrite(p) == /\ pc[p] = "c_write"
             /\ IF lk.st = "empty" /\ lk.by = p THEN lk' = [lk EXCEPT !.st = "full"]
                                               ELSE UNCHANGED lk
             /\ Go(p, "c_vf") /\ KeepG /\ KeepE /\ KeepR
CVf(p) == TestF(p, "c_vf", "c_vrd", "c_drop_no")
\* read_lock && name and pid mine (new: and the token): "claimed", else "lost the race".
CVrd(p) == /\ pc[p] = "c_vrd"
           /\ Go(p, IF Snap.st = "full" /\ Name(Snap.by) = Name(p) /\ Snap.pid = MyPid(p)
                       /\ (New(p) => Snap.by = p)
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
\* A --token that differs: refused. --token, or the name matches: rm -f path (new: if it
\* still reads as judged).
RRd(p) == /\ pc[p] = "r_rd"
          /\ Go(p, IF Snap.st = "full" /\ Mine(p, Snap)
                   THEN IF New(p) THEN "r_chk" ELSE "r_rm" ELSE "r_drop")
          /\ snap' = IF New(p) THEN Set(snap, p, Snap) ELSE snap
          /\ KeepG /\ UNCHANGED lk /\ KeepE
          /\ UNCHANGED <<mode, live, owner, ostart, freedOther, phase, wrongLive>>
RChk(p) == /\ pc[p] = "r_chk"
           /\ Go(p, IF lk.st # "absent" /\ View(lk) = View(snap[p]) THEN "r_rm" ELSE "r_drop")
           /\ Forget(p)
RRm(p) == /\ pc[p] = "r_rm"
          /\ lk' = NoLock
          /\ freedOther' = (freedOther \/ (lk.by \in Procs \ {p} /\ pc[lk.by] \in Holding))
          /\ Go(p, "r_drop")
          /\ KeepG /\ KeepE /\ UNCHANGED <<mode, snap, live, owner, ostart, phase, wrongLive>>
RDrop(p) == Drop(p, "r_drop", "done")

\* ---- the environment -------------------------------------------------------
\* kill -9: no trap; the kernel drops the run's flock; the guard dir stays.
Die(p) == /\ Deaths /\ pc[p] \notin {"done", "dead"}
          /\ pc' = Set(pc, p, "dead") /\ alive' = Set(alive, p, FALSE)
          /\ salive' = [s \in SPids |-> IF s[1] = p THEN FALSE ELSE salive[s]]
          /\ fl' = IF fl[1] = p THEN NoRun ELSE fl
          /\ KeepD /\ UNCHANGED <<lk, reused, sreused>> /\ KeepR
ReuseAgent(x) == /\ PidReuse /\ ~alive[x] /\ ~reused[x] /\ reused' = Set(reused, x, TRUE)
                 /\ KeepG /\ UNCHANGED <<lk, alive, salive, sreused, pc>> /\ KeepR
ReuseRun(s) == /\ PidReuse /\ ~salive[s] /\ ~sreused[s] /\ sreused' = Set(sreused, s, TRUE)
               /\ KeepG /\ UNCHANGED <<lk, alive, reused, salive, pc>> /\ KeepR
LockAges == /\ LockAging /\ lk.st = "full" /\ ~lk.old /\ lk' = [lk EXCEPT !.old = TRUE]
            /\ KeepG /\ KeepE /\ UNCHANGED pc /\ KeepR
\* 10 s pass (new script only): a pid-less guard, once its maker is gone and no live run is
\* between its mkdir and its pid write; an empty lock, once no live run is between its create
\* and its write.
GuardAges == /\ FlockGuard /\ guard /\ gpid = NoRun /\ ~gold /\ ~salive[gby]
             /\ \A q \in Procs : pc[q] \notin {"g_w", "n_st", "n_pid"}
             /\ gold' = TRUE /\ UNCHANGED <<guard, gpid, gby, gstart, fl>>
             /\ UNCHANGED lk /\ KeepE /\ UNCHANGED pc /\ KeepR
EmptyAges == /\ FlockGuard /\ lk.st = "empty" /\ ~lk.old
             /\ \A q \in Procs : pc[q] # "c_write"
             /\ lk' = [lk EXCEPT !.old = TRUE]
             /\ KeepG /\ KeepE /\ UNCHANGED pc /\ KeepR

Step(p) == \/ GMk(p) \/ GW(p) \/ GRd(p) \/ GKill(p) \/ GRm(p)
           \/ NFlock(p) \/ NMk(p) \/ NSt(p) \/ NPid(p) \/ NVer(p) \/ NRd(p) \/ NKill(p)
           \/ NChk(p) \/ NRm(p) \/ NRm0(p)
           \/ CF(p) \/ CRd(p) \/ CKill(p) \/ CStart(p) \/ CDec(p) \/ CChk(p) \/ CRm(p)
           \/ CCreate(p) \/ CWrite(p) \/ CVf(p) \/ CVrd(p) \/ CDropOk(p) \/ CDropNo(p)
           \/ Leave(p) \/ KF(p) \/ KRd(p) \/ KKill(p) \/ KStart(p) \/ KDec(p) \/ Use(p)
           \/ RF(p) \/ RRd(p) \/ RChk(p) \/ RRm(p) \/ RDrop(p)

Next == \/ \E p \in Procs : Step(p) \/ Die(p)
        \/ \E x \in Agents : ReuseAgent(x)
        \/ \E s \in SPids : ReuseRun(s)
        \/ LockAges \/ GuardAges \/ EmptyAges

Spec == Init /\ [][Next]_vars

TypeOK == /\ guard \in BOOLEAN /\ gold \in BOOLEAN
          /\ lk.st \in {"absent", "empty", "full"}
          /\ Old \subseteq Procs

\* ---- properties --------------------------------------------------------------
MutualExclusion == Cardinality({p \in Procs : pc[p] \in Holding}) <= 1
\* At most one agent runs a device command that its check just allowed.
UseExclusion == Cardinality({p \in Procs : pc[p] = "use"}) <= 1
\* At most one run is inside the guard.
GuardExclusion == Cardinality({p \in Procs : pc[p] \in Guarded}) <= 1
\* A release (by token or by name) never removes the lock of another agent
\* that holds it (its claim said "claimed" and its release has not started).
NoForeignRelease == ~freedOther
\* Bounded proxies for "a dead holder is eventually reclaimable":
\* no read_lock verdict (its kill -0 and start-time steps, as the script runs
\* them) ever calls the lock of a dead agent live, so a claim can reclaim it.
\* (A --no-pid lock has no such steps: it is live until --stale-hours, by
\* design, and is not covered.) ...
DeadHolderReclaimable == ~wrongLive
\* ... and a guard left by a dead run can be broken. Old script: its pid file
\* names a PID that fails kill -0. New script: it has no pid (broken once 10 s
\* old), or its PID is not reused, or it has a start file to tell reuse apart.
DeadGuardBreakable ==
  (guard /\ ~salive[gby] /\ (gpid = NoRun \/ ~salive[gpid])) =>
     IF FlockGuard THEN gpid = NoRun \/ ~sreused[gpid] \/ gstart # NoRun
     ELSE gpid # NoRun /\ ~sreused[gpid]

Show(x) == IF x = None THEN "-" ELSE x
RunName(r) == <<r[1], IF r[2] = "c" THEN "claim" ELSE "release">>
Alias == [ pc    |-> pc,
           flock |-> IF fl = NoRun THEN "free" ELSE RunName(fl),
           guard |-> IF ~guard THEN "absent" ELSE IF gpid = NoRun THEN "no pid"
                     ELSE <<"pid of", RunName(gpid),
                            IF gstart = NoRun THEN "no start" ELSE <<"start of", RunName(gstart)>>>>,
           lock  |-> IF lk.st = "absent" THEN "absent"
                     ELSE <<lk.st, "of", lk.by, IF lk.old THEN "old" ELSE "fresh">>,
           alive |-> alive ]
=============================================================================
