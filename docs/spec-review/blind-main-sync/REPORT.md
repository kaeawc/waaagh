# TLA+ model of the main-sync.sh lock (blind lane)

> Kept as the lane wrote it for #480 (see `docs/spec-review.md`). The input was
> `git show 3a2643c:skills/orchestrate/scripts/main-sync.sh`. The `.out` files it names are not
> committed: run TLC on a `.cfg` to get its trace.

Files: `MainSyncLock.tla` (spec), `*.cfg` (one per configuration), `*.out` (TLC output with full traces),
`stall_trap_trace.out` (trace from the first run, before the EXIT-trap teardown was added to the bounded-stall windows).

## Protocol as read from the script (lines 63-119)
- **Acquire**: `mkdir $lock`, then `printf $$ > $lock/pid`, then `printf own_start > $lock/start`. These are three separate steps.
- **Staleness (`lock_stale`)**: no dir means not stale. Then `cat pid`. With no pid, the lock is stale if `find -mmin +1` matches (dir older than 1 min).
  With a pid, it is stale if `lstart_of pid` is empty (dead) or if the start file is non-empty and differs (PID reused). Each read is a separate step.
- **Reclaim**: if stale, `mkdir $lock.reclaim`. Under that mutex it calls `lock_stale` again, then `rm -f pid start` and `rmdir lock`, then `rmdir mutex`.
  If the mutex already exists, the waiter runs `stat` on its mtime and then `date`. When the mutex is older than 30 s, it runs `rmdir` on whatever mutex is there now.
  Everyone then goes back to a plain `mkdir $lock`.
- **Release**: EXIT trap: `cat pid == $$`, then `rm -f pid start`, then `rmdir lock`.
- **Intended guarantee** (from the comments): two main-sync runs never run fetch/merge in the same checkout at the same time. A lock is reclaimed only when it is really stale, and "a lock made after the check is never touched".

## (a) Invariants
| Name | Meaning | Why it matters |
|---|---|---|
| `MutualExclusion` | at most one instance is in the critical section (fetch / move-aside / `merge --ff-only`) | this is the guarantee the script exists for |
| `HolderOwnsLock` | while an instance is in its critical section, the lock dir exists and its pid file names that instance | stronger and earlier signal: someone deleted or overwrote a live holder's lock. That is always one step away from a double holder, and it also makes the holder's EXIT trap misbehave |
| `DeadLockRecognisable` | if the process recorded in the pid file is gone (dead, or its PID now belongs to another incarnation), `lock_stale` returns true now (or the lock is pid-less and will turn stale with time) | liveness in safety form: otherwise every later run waits `--wait` seconds and exits 4, forever |
| `TypeOK` | pc domain | sanity |

## (b) Abstractions
- **Granularity.** Every filesystem or /proc operation is its own atomic action: mkdir, each file write, each `cat`, the `lstart_of` read, `find -mmin`, `stat`, `date`, each `rm`, each `rmdir`.
  `rm -f pid start` is two unlinks. `rmdir` fails on a non-empty dir. A write redirection into a vanished dir fails, and under `set -e` the process exits without a trap (no trap is installed yet).
  Creating or removing a file updates the dir mtime.
- **Processes.** These are worker slots, each running main-sync `MaxRuns` times. Each run takes a fresh dead PID, and its start time is a per-PID generation counter (PID reuse). An optional `ForeignSpawn`/`ForeignDie` adds unrelated processes that reuse dead PIDs.
  `lstart_of(p)` is the generation if p is alive, otherwise empty.
- **Faults.** `Kill` is SIGKILL at any step with no trap, capped by `MaxKills`. `GiveUp` models exit 4 at any time while the lock is busy (it abstracts the loop counter). Normal exit runs the EXIT trap.
- **Time.** A tick is 30 s and the clock is bounded by `MaxTime`. A mutex counts as "older than 30 s" iff `now - mtime >= 2` ticks, and a pid-less lock is "older than 1 min" iff `>= 3` ticks. These are conservative under the bounded assumption below.
  With `Bounded = TRUE`, a tick cannot pass while any process has already spent a tick inside a timing-sensitive window. The windows are:
  - mkdir to start written
  - holding the reclaim mutex
  - from `stat` of the mutex to its `rmdir`
  - EXIT-trap teardown

  In other words, no such window lasts more than 30 s. With `Bounded = FALSE`, any process can stall for any length of time.
- **Left out.** The git work itself (it is just "cs"), the 0.1 s / 0.05 s sleeps, the exact retry count, and the `ps lstart` path (non-Linux). Non-numeric pid file content is left out, as are partial writes: a truncated-but-empty pid file reads the same as no file.
  Also left out: clock skew, and filesystem behaviour on NFS (mkdir/rmdir are taken as atomic and coherent).
- **What-if switch `AtomicStale`** (not the script). It evaluates `lock_stale` in one atomic step. I used it only to separate the read race from the other hazards. `InitStalePid` starts with a lock left behind by a dead process, which shortens traces.

## (c) TLC results
| Config | Setting | Result | States (distinct) |
|---|---|---|---|
| `NoTime.cfg` | 2 instances, up to 4 runs each, **no clock, no kills, no foreign PIDs, no stalls** | **MutualExclusion violated** (41-state trace) | 908,598 (484,615) |
| `NoTime.cfg` with MaxRuns=2 (first try) | same, fewer runs | pass, exhaustive | 502,687 (274,405) |
| `Base.cfg` | 3 instances, bounded stalls, no kills | **HolderOwnsLock violated** (28 states). Same read race, with a slow outside-mutex `lock_stale` | 7,957,593 (3,392,655) |
| `CrashReuse.cfg` | 2 instances, 1 kill, foreign PID reuse, bounded | **DeadLockRecognisable violated** (7 states) | 2,260 (1,352) |
| `Stall.cfg` | real script, 2 instances, unbounded stalls | **MutualExclusion violated** (24 states) | 96,650 (46,724) |
| `WhatIfAtomicNoFault.cfg` | atomic lock_stale, 3 instances, no kills, bounded | pass, exhaustive | 582,685 (236,671) |
| `WhatIfAtomicCrash.cfg` | atomic, 3 instances, 1 kill, bounded | pass, exhaustive | 11,615,683 (5,505,409) |
| `WhatIfAtomicCrash2.cfg` | atomic, inherited stale lock + 1 kill, 3 instances, bounded | **HolderOwnsLock violated** (38 states) | 77,615,365 (22,663,211) |
| `WhatIfAtomicStall.cfg` | atomic, no kills, unbounded stalls | **HolderOwnsLock violated** (14 states) | 184,771 (62,911) |

### Trace 1: read race in `lock_stale` (NoTime, no faults at all)
1. Run A1 holds the lock and is in its EXIT trap. Waiter B fails mkdir, enters `lock_stale`, and reads `pid` = A1.
2. Before B's `lstart_of`, A1's trap removes pid, start and the dir, and A1 exits. B's `lstart_of(A1)` is empty, so B decides "stale" about a lock that no longer exists.
3. B takes the reclaim mutex. Meanwhile run A2 has made a new lock and is working. B's second `lock_stale` reads `pid` = A2.
4. A2 finishes and its trap removes the lock. Run A3 runs `mkdir lock` and writes its pid. B's `lstart_of(A2)` is empty, so it reports "still stale".
5. B runs `rm -f pid start` and `rmdir` on **A3's fresh lock**: the rmdir succeeds because A3's files were just deleted. B releases the mutex, runs `mkdir lock` and enters the critical section. A3 is also in it. **Two holders.**

The re-check under the mutex does not help, because live holders release and new holders acquire without taking the mutex. The pid the check read is not tied to the dir it then deletes.
The window is microseconds wide, but it needs nothing abnormal: only a stream of back-to-back main-sync runs (several merges finishing together).

### Trace 2: stalled creator (Stall.cfg)
1. A runs `mkdir lock` and then stalls for more than 60 s before writing its pid (SIGSTOP, swap, heavy load).
2. B sees a pid-less lock older than 1 min, takes the mutex and re-checks: still pid-less and old, so stale.
3. A wakes and writes pid and start, then enters the critical section.
4. B removes pid and start, runs `rmdir lock` (now empty), releases the mutex, runs `mkdir lock` and enters the critical section. **Two holders.**

A related trace (`stall_trap_trace.out`): a holder's EXIT trap stalls for more than 1 min between `rm pid` and `rmdir`. A waiter reclaims, the trap finishes and frees the lock, a third run takes it, and the waiter deletes that run's pid.

### Trace 3: abandoned-mutex rmdir race (WhatIfAtomicCrash2, holds even with atomic lock_stale)
1. A lock is left by a dead PID. W1 takes the reclaim mutex and is SIGKILLed.
2. More than 30 s later, W2 and W3 both run `stat` on the old mutex and see it is old.
3. W2 runs `rmdir` on the old mutex, then takes a **new** mutex.
4. W3's `rmdir "$lock.reclaim"` now removes **W2's fresh mutex** (its stat was of the old one), and W3 takes the mutex as well. Both judge the dead lock stale.
5. W2 removes the lock, releases the mutex, makes a new lock and writes pid and start. W3 then runs `rm -f pid start` on W2's live lock (and its `rmdir` would delete it). **W2 holds the critical section without a lock.**

The stat-then-rmdir is a check-then-act on a name, not on an object. It only needs one crash while the mutex is held. The script explicitly plans for that crash (the 30 s rule).

### Trace 4: unrecognisable dead lock (CrashReuse)
1. A runs mkdir and writes its pid, then is SIGKILLed before writing `start`.
2. A's PID is reused by any long-lived unrelated process.
3. `lock_stale` now sees a live pid and an empty start (`[[ -z $s ]]` means "not stale").

The lock is never reclaimed while that process lives, and every main-sync exits 4. This is a liveness failure, not a safety one.

## (d) Verdict
The lock is **not correct**. Mutual exclusion is violated:
- under fault-free, stall-free operation, through the non-atomic read race in `lock_stale` against normal release and re-acquire (Trace 1);
- after a single crash while the reclaim mutex is held (Trace 3);
- when a process stalls for more than 60 s / 30 s inside the mkdir-to-pid, trap-teardown or mutex windows (Trace 2), which is the time-based heuristic's inherent limit.

There is also a liveness hole: a SIGKILL between the pid and start writes, plus PID reuse, gives a permanently stuck lock (Trace 4).

With `lock_stale` made atomic, and with no crashes and no long stalls, the protocol passes exhaustively (WhatIfAtomicNoFault, WhatIfAtomicCrash). So the reclaim-under-mutex idea is sound in itself.

The root problem is that the reclaimer deletes by **name** (`$lock/pid`, `$lock`, `$lock.reclaim`) after judging a possibly different incarnation. Possible repairs:
- Rename the stale dir to a unique name before inspecting or deleting it: `mv lock lock.dead.$$` is atomic, then check that the moved dir's pid is the one judged stale.
- Use `flock(1)` on a file descriptor, where the kernel releases on death.
- Write pid and start into a temp dir and `mv` it into place, so a lock is never pid-less or start-less.

The practical probability is low, since Trace 1 needs microsecond-wide windows in a burst of runs. The cost of a violation is two concurrent `git fetch`/`merge --ff-only` runs plus moving build dirs aside in one checkout.

## (e) Effort
- Wall time: about 21 min from reading the script to final runs, including about 4 min and about 3 min for the two longest TLC runs.
- TLC invocations: 17. No SANY parse errors.
- Problems hit before the model checked as intended:
  1. The first Base run (MaxRuns=2) took 4 min and found the trap-teardown stall. I had left that window out of the "bounded" set, so I added it, because the bounded config must mean that all short windows are short. That trace is kept as a Stall finding.
  2. NoTime with MaxRuns=2 passed: too few runs to show the race. Raising it to 4 found the race.
  3. WhatIfAtomicCrash2 with 4 instances and 2 kills hit the 300 s timeout (27M distinct states). I replaced the first kill with an inherited stale lock (`InitStalePid`).
  4. An Init precedence bug (`x = IF .. ELSE y /\ z` swallowed the conjunct) gave "not a legal state". Adding parentheses fixed it.
