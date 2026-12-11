---------------------------- MODULE MainSyncLock ----------------------------
(* Model of the lock protocol in main-sync.sh (lines 63-119):
   lock      = mkdir <gitdir>/main-sync.lock, then write pid file, then start file
   staleness = lock_stale(): no pid -> stale iff dir mtime older than 1 min;
               pid dead -> stale; pid alive with start != recorded start -> stale
   reclaim   = mkdir <lock>.reclaim mutex; re-judge; rm pid; rm start; rmdir lock;
               rmdir mutex.  A mutex older than 30 s is rmdir'ed by any waiter.
   release   = EXIT trap: if pid file == $$ then rm pid; rm start; rmdir lock.
   Every shell step that touches the filesystem is one atomic action.
   Time: one Tick = 30 s.  Mutex "abandoned" iff now - mtime >= MutexAge (2 ticks
   => certainly > 30 s); pid-less lock stale iff now - mtime >= PidlessAge (3).   *)
EXTENDS Integers, FiniteSets, TLC

CONSTANTS W,            \* main-sync instances (worker slots)
          Pids,         \* PID pool, e.g. 1..3 (0 = no pid)
          MaxGen,       \* max (re)uses of a PID (start-time generations)
          MaxTime,      \* clock bound (ticks)
          MaxRuns,      \* runs per worker slot
          MaxKills,     \* SIGKILLs the environment may deliver
          AllowForeign, \* unrelated processes may take dead PIDs (PID reuse)
          Bounded,      \* TRUE: no process stays > 1 tick in a timing-sensitive window
          MutexAge, PidlessAge,
          InitStalePid, \* 0, or a PID whose dead process left a lock behind at start
          AtomicStale   \* WHAT-IF only: TRUE evaluates lock_stale in one atomic step
                        \* (not what the script does; used to isolate other hazards)

NONE == 0
NOSTART == -1

VARIABLES now, alive, gen, foreign, kills,
          lockEx, lockPid, lockPidGen, lockStart, lockMt,
          mutEx, mutMt,
          pc, me, myStart, runs, ctx, h, cur, m, winT

vars == <<now, alive, gen, foreign, kills, lockEx, lockPid, lockPidGen, lockStart,
          lockMt, mutEx, mutMt, pc, me, myStart, runs, ctx, h, cur, m, winT>>

StaleSteps == {"s_d", "s_pid", "s_mmin", "s_cur", "s_start"}

Lstart(p) == IF alive[p] THEN gen[p] ELSE NOSTART   \* lstart_of: empty if dead

Init ==
  /\ now = 0 /\ alive = [p \in Pids |-> FALSE]
  /\ gen = [p \in Pids |-> IF p = InitStalePid THEN MaxGen ELSE 0]  \* that PID is not reused
  /\ foreign = [p \in Pids |-> FALSE] /\ kills = 0
  /\ lockEx = (InitStalePid # NONE) /\ lockPid = InitStalePid /\ lockPidGen = MaxGen
  /\ lockStart = (IF InitStalePid # NONE THEN MaxGen ELSE NOSTART) /\ lockMt = 0
  /\ mutEx = FALSE /\ mutMt = 0
  /\ pc = [w \in W |-> "idle"] /\ me = [w \in W |-> NONE] /\ myStart = [w \in W |-> NOSTART]
  /\ runs = [w \in W |-> 0] /\ ctx = [w \in W |-> 1] /\ h = [w \in W |-> NONE]
  /\ cur = [w \in W |-> NOSTART] /\ m = [w \in W |-> -1] /\ winT = [w \in W |-> 0]

Go(w, l) == pc' = [pc EXCEPT ![w] = l]
LockVars == <<lockEx, lockPid, lockPidGen, lockStart, lockMt>>
Env == <<now, alive, gen, foreign, kills>>

\* worker starts a run: fresh process gets a dead PID (own_start = its start time)
Start(w) ==
  /\ pc[w] = "idle"
  /\ \E p \in Pids :
       /\ ~alive[p] /\ gen[p] < MaxGen
       /\ alive' = [alive EXCEPT ![p] = TRUE] /\ gen' = [gen EXCEPT ![p] = gen[p] + 1]
       /\ foreign' = [foreign EXCEPT ![p] = FALSE]
       /\ me' = [me EXCEPT ![w] = p] /\ myStart' = [myStart EXCEPT ![w] = gen[p] + 1]
  /\ Go(w, "mkdir")
  /\ UNCHANGED <<now, kills, LockVars, mutEx, mutMt, runs, ctx, h, cur, m, winT>>

Finish(w) ==
  /\ alive' = [alive EXCEPT ![me[w]] = FALSE]
  /\ runs' = [runs EXCEPT ![w] = runs[w] + 1]
  /\ pc' = [pc EXCEPT ![w] = IF runs[w] + 1 < MaxRuns THEN "idle" ELSE "done"]

Exit(w) ==
  /\ pc[w] = "exit" /\ Finish(w)
  /\ UNCHANGED <<now, gen, foreign, kills, LockVars, mutEx, mutMt, me, myStart, ctx, h, cur, m, winT>>

\* SIGKILL / OOM / power-off of a main-sync process at any point: no trap runs
Kill(w) ==
  /\ pc[w] \notin {"idle", "done"} /\ kills < MaxKills
  /\ kills' = kills + 1 /\ Finish(w)
  /\ UNCHANGED <<now, gen, foreign, LockVars, mutEx, mutMt, me, myStart, ctx, h, cur, m, winT>>

\* line 101: mkdir "$lock"
MkdirLock(w) ==
  /\ pc[w] = "mkdir"
  /\ IF ~lockEx
     THEN /\ lockEx' = TRUE /\ lockPid' = NONE /\ lockStart' = NOSTART /\ lockMt' = now
          /\ UNCHANGED lockPidGen
          /\ Go(w, "wpid") /\ winT' = [winT EXCEPT ![w] = now] /\ UNCHANGED ctx
     ELSE /\ Go(w, "s_d") /\ ctx' = [ctx EXCEPT ![w] = 1] /\ UNCHANGED <<LockVars, winT>>
  /\ UNCHANGED <<Env, mutEx, mutMt, me, myStart, runs, h, cur, m>>

\* line 118: --wait exhausted, exit 4 (allowed whenever the lock is busy)
GiveUp(w) ==
  /\ pc[w] = "mkdir" /\ lockEx /\ Go(w, "exit")
  /\ UNCHANGED <<Env, LockVars, mutEx, mutMt, me, myStart, runs, ctx, h, cur, m, winT>>

\* line 102: printf $$ > "$lock/pid" ; printf own_start > "$lock/start"
\* A redirection into a vanished dir fails and set -e exits (no trap yet).
WritePid(w) ==
  /\ pc[w] = "wpid"
  /\ IF lockEx
     THEN /\ lockPid' = me[w] /\ lockPidGen' = gen[me[w]]
          /\ lockMt' = IF lockPid = NONE THEN now ELSE lockMt
          /\ Go(w, "wstart")
     ELSE /\ Go(w, "exit") /\ UNCHANGED <<lockPid, lockPidGen, lockMt>>
  /\ UNCHANGED <<Env, lockEx, lockStart, mutEx, mutMt, me, myStart, runs, ctx, h, cur, m, winT>>

WriteStart(w) ==
  /\ pc[w] = "wstart"
  /\ IF lockEx
     THEN /\ lockStart' = myStart[w]
          /\ lockMt' = IF lockStart = NOSTART THEN now ELSE lockMt
          /\ Go(w, "cs")
     ELSE /\ Go(w, "exit") /\ UNCHANGED <<lockStart, lockMt>>
  /\ UNCHANGED <<Env, lockEx, lockPid, lockPidGen, mutEx, mutMt, me, myStart, runs, ctx, h, cur, m, winT>>

\* critical section (fetch / merge --ff-only), then exit -> EXIT trap (line 119)
LeaveCS(w) ==
  /\ pc[w] = "cs" /\ Go(w, "tr_read")
  /\ UNCHANGED <<Env, LockVars, mutEx, mutMt, me, myStart, runs, ctx, h, cur, m, winT>>

TrapRead(w) ==
  /\ pc[w] = "tr_read"
  /\ Go(w, IF lockEx /\ lockPid = me[w] THEN "tr_rmpid" ELSE "exit")
  /\ UNCHANGED <<Env, LockVars, mutEx, mutMt, me, myStart, runs, ctx, h, cur, m, winT>>

\* shared removal steps: rm -f pid ; rm -f start ; rmdir lock (fails if non-empty)
RmPid(w, from, to) ==
  /\ pc[w] = from
  /\ IF lockEx /\ lockPid # NONE
     THEN lockPid' = NONE /\ lockMt' = now ELSE UNCHANGED <<lockPid, lockMt>>
  /\ Go(w, to)
  /\ UNCHANGED <<Env, lockEx, lockPidGen, lockStart, mutEx, mutMt, me, myStart, runs, ctx, h, cur, m, winT>>
RmStart(w, from, to) ==
  /\ pc[w] = from
  /\ IF lockEx /\ lockStart # NOSTART
     THEN lockStart' = NOSTART /\ lockMt' = now ELSE UNCHANGED <<lockStart, lockMt>>
  /\ Go(w, to)
  /\ UNCHANGED <<Env, lockEx, lockPid, lockPidGen, mutEx, mutMt, me, myStart, runs, ctx, h, cur, m, winT>>
RmdirLock(w, from, to) ==
  /\ pc[w] = from
  /\ IF lockEx /\ lockPid = NONE /\ lockStart = NOSTART
     THEN lockEx' = FALSE ELSE UNCHANGED lockEx
  /\ Go(w, to)
  /\ UNCHANGED <<Env, lockPid, lockPidGen, lockStart, lockMt, mutEx, mutMt, me, myStart, runs, ctx, h, cur, m, winT>>

\* ---- lock_stale (lines 86-97), one step per filesystem/proc read ----
StaleRet(w, st) ==
  IF ctx[w] = 1 THEN (IF st THEN "rmkdir" ELSE "mkdir")
                ELSE (IF st THEN "r_rmpid" ELSE "r_rel")

StaleAtomic ==
  lockEx /\ IF lockPid = NONE THEN now - lockMt >= PidlessAge
            ELSE (~alive[lockPid] \/ (lockStart # NOSTART /\ lockStart # gen[lockPid]))

SD(w) ==   \* [[ -d "$lock" ]] || return 1
  /\ pc[w] = "s_d"
  /\ IF AtomicStale THEN Go(w, StaleRet(w, StaleAtomic))
     ELSE Go(w, IF lockEx THEN "s_pid" ELSE StaleRet(w, FALSE))
  /\ UNCHANGED <<Env, LockVars, mutEx, mutMt, me, myStart, runs, ctx, h, cur, m, winT>>
SPid(w) == \* h=$(cat "$lock/pid")
  /\ pc[w] = "s_pid"
  /\ LET v == IF lockEx THEN lockPid ELSE NONE
     IN /\ h' = [h EXCEPT ![w] = v] /\ Go(w, IF v = NONE THEN "s_mmin" ELSE "s_cur")
  /\ UNCHANGED <<Env, LockVars, mutEx, mutMt, me, myStart, runs, ctx, cur, m, winT>>
SMmin(w) == \* find "$lock" -maxdepth 0 -mmin +1
  /\ pc[w] = "s_mmin"
  /\ Go(w, StaleRet(w, lockEx /\ now - lockMt >= PidlessAge))
  /\ UNCHANGED <<Env, LockVars, mutEx, mutMt, me, myStart, runs, ctx, h, cur, m, winT>>
SCur(w) == \* cur=$(lstart_of "$h"); [[ -n "$cur" ]] || return 0
  /\ pc[w] = "s_cur"
  /\ LET c == Lstart(h[w])
     IN IF c = NOSTART THEN Go(w, StaleRet(w, TRUE)) /\ UNCHANGED cur
        ELSE Go(w, "s_start") /\ cur' = [cur EXCEPT ![w] = c]
  /\ UNCHANGED <<Env, LockVars, mutEx, mutMt, me, myStart, runs, ctx, h, m, winT>>
SStart(w) == \* s=$(cat "$lock/start"); [[ -z $s || $cur == $s ]] || return 0; return 1
  /\ pc[w] = "s_start"
  /\ LET s == IF lockEx THEN lockStart ELSE NOSTART
     IN Go(w, StaleRet(w, s # NOSTART /\ s # cur[w]))
  /\ UNCHANGED <<Env, LockVars, mutEx, mutMt, me, myStart, runs, ctx, h, cur, m, winT>>

\* ---- reclaim (lines 106-113) ----
MkdirMutex(w) ==
  /\ pc[w] = "rmkdir"
  /\ IF ~mutEx
     THEN /\ mutEx' = TRUE /\ mutMt' = now /\ ctx' = [ctx EXCEPT ![w] = 2]
          /\ Go(w, "s_d") /\ winT' = [winT EXCEPT ![w] = now]
     ELSE /\ Go(w, "rstat") /\ UNCHANGED <<mutEx, mutMt, ctx, winT>>
  /\ UNCHANGED <<Env, LockVars, me, myStart, runs, h, cur, m>>
RelMutex(w) == \* rmdir "$lock.reclaim" || true ; continue
  /\ pc[w] = "r_rel" /\ mutEx' = FALSE /\ Go(w, "mkdir")
  /\ UNCHANGED <<Env, LockVars, mutMt, me, myStart, runs, ctx, h, cur, m, winT>>
StatMutex(w) == \* m=$(stat -c %Y "$lock.reclaim")
  /\ pc[w] = "rstat"
  /\ m' = [m EXCEPT ![w] = IF mutEx THEN mutMt ELSE -1]
  /\ Go(w, "rdate") /\ winT' = [winT EXCEPT ![w] = now]
  /\ UNCHANGED <<Env, LockVars, mutEx, mutMt, me, myStart, runs, ctx, h, cur>>
DateCheck(w) == \* (( $(date +%s) - m > 30 ))
  /\ pc[w] = "rdate"
  /\ Go(w, IF m[w] # -1 /\ now - m[w] >= MutexAge THEN "rrmdir2" ELSE "mkdir")
  /\ UNCHANGED <<Env, LockVars, mutEx, mutMt, me, myStart, runs, ctx, h, cur, m, winT>>
RmdirStaleMutex(w) == \* rmdir "$lock.reclaim" -- whichever mutex is there now
  /\ pc[w] = "rrmdir2" /\ mutEx' = FALSE /\ Go(w, "mkdir")
  /\ UNCHANGED <<Env, LockVars, mutMt, me, myStart, runs, ctx, h, cur, m, winT>>

\* ---- environment ----
InWindow(w) ==
  \/ pc[w] \in {"wpid", "wstart"}                                   \* mkdir .. start written
  \/ (ctx[w] = 2 /\ pc[w] \in StaleSteps)                           \* holding the mutex
  \/ pc[w] \in {"r_rmpid", "r_rmstart", "r_rmdir", "r_rel"}
  \/ pc[w] \in {"rdate", "rrmdir2"}                                 \* stat .. rmdir of mutex
  \/ pc[w] \in {"tr_rmpid", "tr_rmstart", "tr_rmdir"}               \* EXIT trap teardown

Tick ==
  /\ now < MaxTime
  /\ Bounded => \A w \in W : InWindow(w) => winT[w] = now
  /\ now' = now + 1
  /\ UNCHANGED <<alive, gen, foreign, kills, LockVars, mutEx, mutMt, pc, me, myStart, runs, ctx, h, cur, m, winT>>

ForeignSpawn == \* an unrelated process reuses a dead PID
  /\ AllowForeign
  /\ \E p \in Pids :
       /\ ~alive[p] /\ gen[p] < MaxGen
       /\ alive' = [alive EXCEPT ![p] = TRUE] /\ gen' = [gen EXCEPT ![p] = gen[p] + 1]
       /\ foreign' = [foreign EXCEPT ![p] = TRUE]
  /\ UNCHANGED <<now, kills, LockVars, mutEx, mutMt, pc, me, myStart, runs, ctx, h, cur, m, winT>>
ForeignDie ==
  /\ \E p \in Pids : alive[p] /\ foreign[p] /\ alive' = [alive EXCEPT ![p] = FALSE]
  /\ UNCHANGED <<now, gen, foreign, kills, LockVars, mutEx, mutMt, pc, me, myStart, runs, ctx, h, cur, m, winT>>

Step(w) ==
  \/ Start(w) \/ Exit(w) \/ Kill(w) \/ MkdirLock(w) \/ GiveUp(w)
  \/ WritePid(w) \/ WriteStart(w) \/ LeaveCS(w) \/ TrapRead(w)
  \/ RmPid(w, "tr_rmpid", "tr_rmstart") \/ RmStart(w, "tr_rmstart", "tr_rmdir")
  \/ RmdirLock(w, "tr_rmdir", "exit")
  \/ SD(w) \/ SPid(w) \/ SMmin(w) \/ SCur(w) \/ SStart(w)
  \/ MkdirMutex(w) \/ RelMutex(w) \/ StatMutex(w) \/ DateCheck(w) \/ RmdirStaleMutex(w)
  \/ RmPid(w, "r_rmpid", "r_rmstart") \/ RmStart(w, "r_rmstart", "r_rmdir")
  \/ RmdirLock(w, "r_rmdir", "r_rel")

Next == Tick \/ ForeignSpawn \/ ForeignDie \/ \E w \in W : Step(w)
Spec == Init /\ [][Next]_vars

\* ---- properties ----
TypeOK == pc \in [W -> {"idle","done","exit","mkdir","wpid","wstart","cs","tr_read",
            "tr_rmpid","tr_rmstart","tr_rmdir","rmkdir","r_rmpid","r_rmstart","r_rmdir",
            "r_rel","rstat","rdate","rrmdir2"} \cup StaleSteps]

\* The guarantee: two main-syncs never fetch/merge in the same checkout at once.
MutualExclusion == \A w1, w2 \in W : (w1 # w2) => ~(pc[w1] = "cs" /\ pc[w2] = "cs")

\* Stronger: while a holder is in its critical section the lock dir it made is
\* still there and still names it (nobody reclaimed / overwrote it).
HolderOwnsLock == \A w \in W : pc[w] = "cs" => (lockEx /\ lockPid = me[w])

\* A lock whose recorded holder is gone must be judged stale (or become stale
\* with time, when it has no pid) -- otherwise every later run exits 4 forever.
HolderGone == lockEx /\ lockPid # NONE
              /\ ~(alive[lockPid] /\ gen[lockPid] = lockPidGen)
StaleNow == ~alive[lockPid] \/ (lockStart # NOSTART /\ gen[lockPid] # lockStart)
DeadLockRecognisable == HolderGone => StaleNow
=============================================================================
