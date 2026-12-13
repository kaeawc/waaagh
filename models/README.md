# Models

Formal models of waaagh's concurrency protocols (epic #478). TLA+ checked with TLC is the chosen
language (#485); the Quint twin of the lock model is kept for the #479 comparison only.

## Checking every model in CI (#487)

| File | What |
|---|---|
| `expected.tsv` | one row per `.cfg` under `models/`: path from the repo root, `pass` or `violation`, tier `ci` or `slow`, the invariant or property a `violation` row must violate (`-` for `pass`), the seconds one check took when measured (a whole number), a note. `pass` is a design that must hold; `violation` is an old design (or a documented residual) whose counterexample is the evidence |
| `check-all.sh` | `check-all.sh [--tier ci\|all] [--timeout SECONDS] [--dir D] [--max-seconds N]`: `--dir` keeps one model directory, `--max-seconds` skips the rows measured over N seconds (a `skip` line each; `dev/pre-push.sh` uses `--max-seconds 30` and leaves the rest to CI, #642); runs `mkdir-lock/check.sh` on each row of the tier, compares its exit code (0 for `pass`, 1 for `violation`; 2, a timeout or any other mismatch fails) and, for `violation`, the `Invariant X is violated` line against the row's invariant (a different one, TypeOK included, fails), prints one line per configuration and a summary. A `.cfg` with no row or a row with no `.cfg` fails before anything runs. `MODELS_CHECK_CMD` replaces the checker (the bats suite stubs it); the default timeout is 600 s a configuration |
| `coverage.tsv` | model directory to the scripts it models |
| `stale-guard.sh` | `stale-guard.sh --base REF --head REF [--body-file FILE]`: fails (exit 1) when a script in `coverage.tsv` changed in `base...head` while nothing under its model directory did |

Tiers: `ci` is every configuration that finishes in under about 3 minutes with 4 workers; `slow`
is the rest, today only `MkdirLock_round2.cfg` (about 200 s; `_mutexage`, about 140 s, and `_fix`,
about 80 s, are `ci`). The `ci` tier took about 6.5 min with 4 workers on an Apple-silicon laptop;
`--tier all` adds about 4 minutes. CI runs `ci` on pushes to main and on PRs that touch `models/`,
a covered script or the workflow; `--tier all` is the workflow's manual run (`workflow_dispatch`).
The stale-model guard is its own workflow, `model-guard.yml`, on every PR, re-run when the body is edited. Adding a configuration
means adding its row to `expected.tsv`.

The escape for the stale-model guard: a line in the PR body, `model-unaffected: <reason>`, with a
reason that says why the change cannot affect what the model models. The line may be indented or
start with a `- ` or `* ` bullet; the key is case-sensitive. An empty reason, or the literal
`<reason>`, fails. The workflow reads the body from the event, not from the shell text. See
`skills/orchestrate/regression-gates.md`, section 5.

## Lock-taking scripts and their models (#507)

Every script under `skills/orchestrate/scripts/` that takes a lock has a row in `coverage.tsv` or
a reason here. None of the six of #507 reused a modelled protocol (none took a flock, none
compared a start time or a token on its lock), so each has its own small model; `gh-budget.sh`
has none, for the reason below. `hold.sh` (#522), `shared-build.sh` (#523) and `_slots.sh`'s
pool lock (#524) have since taken the flock protocol of `device-lock.sh`, and their models were
updated with it.

| Script | Lock | Model |
|---|---|---|
| `main-sync.sh` | `<lock>` (flock) | `mkdir-lock/` |
| `approval-refresh.sh` | `approval-refresh.flock` | `approval-refresh-lock/` |
| `device-lock.sh` | `<host path>.flock` (`<state root>/host-claim.lock.flock`, or `<path>.flock` in a dir outside the state root), `<path>.guard` | `device-lock/`: one lock file, one flock and one guard; the split layout (#626) is not modelled |
| `lane-claim.sh` | `.lanes.flock` (flock), then `.lanes.lock` (mkdir, owner pid and start) | `lane-claim-lock/` |
| `hold.sh` | `holds.flock` (flock), then `holds.lock` (mkdir, owner pid and start) | `hold-lock/` |
| `shared-build.sh` | `<key>.flock` (flock), then `<key>.lock` (mkdir, owner pid and start) | `shared-build-lock/` |
| `_slots.sh` | `POOL/.lock.flock` (flock, fd 8), then `POOL/.lock` (mkdir, pid and start), and the slot dirs | `slots-lock/` |
| `pr-merge.sh` | `sensitive.flock` (flock, only to take, judge, break and release), then `locks/sensitive-*` (mkdir, pr, pattern and at; TTL) | `merge-sensitive-lock/` |
| `gh-budget.sh` | `gh-budget/lock` | none: best effort by design (below) |

`gh-budget.sh` has no model because its lock is advisory by design. After about 10 s of
contention the caller proceeds unlocked (`return 1  # ... proceed unlocked`), so two callers in the
locked section are an intended outcome, not a failure a model could find. The lock protects only
pacing hints: the per-priority `last-<resource>-<prio>` slot time and a decrement of the cached
`remaining`. That cache is replaced from `/rate_limit` every 20 s (`GH_BUDGET_TTL`). A double hold
or a lost update spaces two calls closer than planned or miscounts one call until the next
refresh. GitHub's own limit, and this script's 403/429 handling, remain the bound. Its break
(`rm -rf` after a failed `kill -0`) and its release (`rm -rf` by path, with no owner check) have the
same races `shared-build.sh`'s had before #523. Those races cost a mis-spaced call here, not a double build or
a double merge.

## mkdir-lock

The directory lock of `skills/orchestrate/scripts/main-sync.sh`: mkdir the lock, write `pid`,
`start` (and, with #475, `token`), judge a lock stale (read pid, check that PID is alive, compare
its start time), reclaim a stale lock under the `<lock>.reclaim` mutex, break a mutex over 30 s
old, and release through the EXIT trap. Three processes, plus a holder that died before the run
(the lock may start out held by it). Any process may be killed at any step (no EXIT trap).
Time is not modelled: "older than 30 s" and "older than 1 min" are flags that may turn on at any
moment, which stands for "the process that made it stalled that long".

Related protocols are in `approval-refresh.sh` and `device-lock.sh` (#486): they have their own
models, `approval-refresh-lock/` and `device-lock/` (below).

| File | What |
|---|---|
| `mkdir-lock/MkdirLock.tla` | the TLA+ model; `Fixed` picks before or after #475 |
| `mkdir-lock/*.cfg` | one TLC configuration per question (below) |
| `mkdir-lock/check.sh` | runs TLC on one configuration (of any model here: pass its path) and prints a counterexample one line per step |
| `mkdir-lock/FlockLock.tla` | the kernel flock that replaces it; `Inherit` gives children the fd |
| `mkdir-lock/mkdir_lock.qnt` | the Quint twin (no PID reuse, no 1 min lock age) |

### Pause points (#489)

Counterexamples replay as bats tests through `orch_pause` points named after the model's actions
(the procedure: [`docs/controlled-interleavings.md`](../docs/controlled-interleavings.md), "From a
counterexample to a test"). When a model action moves, move its point too.

| Point | Script | Model action | Replayed in |
|---|---|---|---|
| `main-sync.locked` | `main-sync.sh`, right after the lock is taken | `FlockLock` `Try(p)` into `cs`; `kill -9` here is `Die(p)` in `cs` | `main-sync.bats`: SESSEE (`MkdirLock.cfg`), and its dead-holder variant |
| `main-sync.busy` | `main-sync.sh`, after a failed try, once per pass of the wait loop | `FlockLock` `Try(p)` not enabled (the lock is held); in `MkdirLock` the waiter's `ChkDir` to `ChkLive` | `main-sync.bats`: SESSEE |

### Running TLC

Needs Java 11 or later and `tla2tools.jar` v1.8.0 or later (the `ALIAS` trace view needs 1.8).
CI uses the jar kept as the asset of this repository's pre-release
`toolchain-tla2tools-1.8.0-20261206` (sha256 `28db9aef…62d6f1b`), because upstream's v1.8.0 is a
rolling pre-release whose jar changes; locally, any 1.8.0 or later jar works:

```sh
mkdir -p .tools/tla-1.8.0
gh release download toolchain-tla2tools-1.8.0-20261206 --repo tinkworks/waaagh --pattern tla2tools.jar --dir .tools/tla-1.8.0
models/mkdir-lock/check.sh MkdirLock.cfg      # or TLA2TOOLS=/path/to/tla2tools.jar
```

`check.sh` takes a config name (looked up next to it) or a path, and exits 0 when no property is
violated, 1 with a counterexample, 2 when TLC could not run. The round-1 and flock configurations
take about a second each; `MkdirLock_round2.cfg` takes 1 to 2.5 min, `_mutexage` about a
minute, `_fix` about 30 s, and the other round-2 ones a few seconds (16 workers). With more than
one worker, two runs may print different counterexamples of the same length;
`TLC_WORKERS=1` prints the same one every time, but is much slower: about 19 min for
`MkdirLock_round2.cfg`, 10.5 min for `_mutexage` and 6 min for `_fix`.

| Configuration | Question | Result |
|---|---|---|
| `MkdirLock.cfg` | before #475 | MutualExclusion violated: the SESSEE trace, 36 states |
| `MkdirLock_fixed.cfg` | #475, nobody stalls 30 s | passes (46,559 states) |
| `MkdirLock_fixed_break.cfg` | #475, an over-30-s mutex may be broken anywhere | violated, 37 states (two reclaimers) |
| `MkdirLock_fixed_break_release.cfg` | #475, only the holder's release breaks it | violated, 44 states (the #475 reviewer's trace) |
| `MkdirLock_fixed_break_reclaim.cfg` | #475, only a waiter breaks it | violated, 37 states |
| `MkdirLock_fixed_lockage.cfg` | #475, a holder stalls over 1 min between mkdir and writing its pid | violated, 18 states |
| `MkdirLock_fixed_pidreuse.cfg` | #475, PIDs reused: is a dead holder's lock always judged stale? | DeadHolderReclaimable violated, 5 states |
| `MkdirLock_round2.cfg` | #475 round 2, every death, no stall over 1 min, put-backs may fail | MutualExclusion violated, 77 states, no stall and no failed put-back in it (about 2.5 min, 16 workers) |
| `MkdirLock_round2_noputfail.cfg` | round 2, put-backs never fail: can a breaker discard a live taker's mutex? | MutexExclusion violated, 50 states |
| `MkdirLock_round2_orphan.cfg` | round 2: can a put-back bring back a mutex its taker already gave up? | NoOrphanMutex violated, 49 states |
| `MkdirLock_round2_lockage.cfg` | round 2, a holder stalls over 1 min between mkdir and writing its pid | MutualExclusion violated, 26 states (the lane's documented window) |
| `MkdirLock_round2_mutexage.cfg` | round 2, a mutex taker stalls over 1 min before writing its pid | MutualExclusion violated, 59 states (73 s); a window the lane does not document |
| `MkdirLock_round2_pidreuse.cfg` | round 2, PIDs reused | DeadHolderReclaimable violated, 5 states (the same pid-without-start wedge as before) |
| `MkdirLock_round2_fix.cfg` | round 2 plus a candidate fix (`R2Fix`: token written first, token re-read before a stale verdict) | MutexExclusion violated, 75 states: `$token` is reused for each of a process's mutex takes |
| `FlockLock.cfg` | the flock replacement, fd closed for children | passes: MutualExclusion, DeadHolderFree, NoOrphanHold (275 states) |
| `FlockLock_inherit.cfg` | flock, children inherit the fd: safety | passes (135 states) |
| `FlockLock_inherit_orphan.cfg` | flock, children inherit the fd: does a child keep the lock? | NoOrphanHold violated, 4 states |

`FlockLock.tla` models the kernel flock that replaces the mkdir lock: an atomic try-lock, and
the lock is released when the last fd to it closes (death included), for one open file on one
lock file (no unlink or recreate of the path). DeadHolderFree and NoOrphanHold hold by
construction there, so they check the modelled kernel axioms, not the script. `Inherit` says
whether a child the holder starts gets the fd. `check.sh` picks the spec from the config name.

`Round2 = TRUE` models the #475 lane's second round exactly as in its uncommitted
`main-sync.sh`: `dir_stale` for both dirs, `mutex_take` with move-aside, compare and put-back,
the reclaimer's token re-read, `mutex_give` by token, and the release through the same
`mutex_take`. The writes inside `mutex_take` run with `set -e` off, so a write into a mutex that
was moved away is ignored, and a write lands in whatever mutex dir is there. `MutexExclusion`
uses a ghost flag per process, set when `mutex_take` returns 0 and cleared by `mutex_give`.

### Running Quint

```sh
npm install --prefix .tools/quint @informalsystems/quint@0.35.0
Q=.tools/quint/node_modules/.bin/quint
cd models/mkdir-lock
$Q run --main prefix_nodeath --invariant mutualExclusion --max-samples 20000 --max-steps 60 mkdir_lock.qnt
HOME=$PWD/../../.tools/home $Q verify --backend tlc --main prefix --invariant mutualExclusion mkdir_lock.qnt
```

Main modules: `prefix`, `prefix_nodeath`, `fixed`, `fixed_break`, `fixed_break_nodeath`.
`quint verify` downloads Apalache (about 190 MB) into `$HOME/.quint` on first use, also for
`--backend tlc`; the `HOME=` above keeps it under `.tools/`.

## approval-refresh-lock

`ApprovalRefreshLock.tla`: the lock of `skills/orchestrate/scripts/approval-refresh.sh` before
#502 (`take_lock` and `cleanup`): `<git-dir>/approval-refresh.lock`, a directory with a `pid` file. Three rounds of: mkdir and write
the pid; else read the pid up to 5 times until non-empty, fail if `kill -0` says it is alive,
else rename the lock to a unique tombstone and remove it if its pid is the one read, or move it
back. The EXIT trap removes the lock when its pid is the run's own. Three runs on one worktree,
any of them killed at any step; the lock may start out left by a dead run. The only timing is the
five reads (0.8 s): with `PidStall = FALSE` they end empty only when the first and last read saw
the same thing with no stall needed, a pid-less dir left by a dead run or no lock dir at all while
no other run is about to mkdir; `PidStall = TRUE` adds a live run stalled
0.8 s between its mkdir and its pid write. Run with `models/mkdir-lock/check.sh models/approval-refresh-lock/<config>`. Every
configuration takes under a second with one worker; the state counts below are with
`TLC_WORKERS=1`.

`ApprovalRefreshFlock.tla` models the fix of #502: a flock on `<git-dir>/approval-refresh.flock`
(atomic, dropped when its holder exits or dies), then, holding it, the judgement of a leftover
`approval-refresh.lock` directory made by an older copy: wait while its pid is alive, or while it
has no pid and is under 2 minutes old; else re-read the pid, and if it is unchanged remove the pid
and rmdir. The older copy is one process (the pre-#502 script), which may have left its directory
before the model starts, alive or dead, and (`OldRun`) may start a run during it. "Over 2 minutes
old" may turn on at any moment, except, with `Stall = FALSE`, on a pid-less directory whose maker
is alive. The fd closed for children is `FlockLock.tla`'s `Inherit = FALSE`, not modelled again.

| Configuration | Question | Result |
|---|---|---|
| `ApprovalRefreshLock.cfg` | deaths, a dead run's lock, no stall, no PID reuse | MutualExclusion violated, 15 states: a reader's stale verdict moves the next holder's lock aside |
| `ApprovalRefreshLock_empty.cfg` | the lock starts out pid-less (a run killed before its pid write) | MutualExclusion violated, 15 states (the same shape) |
| `ApprovalRefreshLock_nodeath.cfg` | nobody killed, lock free at the start, 3 runs | MutualExclusion violated, 17 states, no crash and no 1 s stall (the third run only pauses for about five commands): a reader that found the path free deletes the next holder's pid-less dir |
| `ApprovalRefreshLock_nodeath4.cfg` | the same with 4 runs | MutualExclusion violated, 15 states: B deletes nothing, but its move of C's dir lets D in and C's pid write lands in D's dir |
| `ApprovalRefreshLock_nodeath_empty.cfg` | nobody killed, a run stalls 1 s before its pid write | MutualExclusion violated, 9 states |
| `ApprovalRefreshLock_pidreuse.cfg` | PIDs reused: is a dead holder's lock reclaimable? | DeadHolderReclaimable violated, 2 states: no start-time check, so every run fails until the unrelated process exits (the invariant only restates that `kill -0` passes a reused PID) |
| `ApprovalRefreshFlock.cfg` | the fix of #502: a flock on `approval-refresh.flock`, then a leftover `approval-refresh.lock` judged by its holder; deaths, every kind of leftover (dead or live, with or without its pid) | passes MutualExclusion and NoOrphanHold (6,947 distinct states); without the re-read of the pid before the removal it fails in 10 states |
| `ApprovalRefreshFlock_pidreuse.cfg` | the same, the dead older copy's PID reused (older copies write no start file) | passes (10,947 distinct states): a reused PID only makes runs wait, then fail |
| `ApprovalRefreshFlock_stall.cfg` | a live older copy stalls over 2 min between its mkdir and its pid write | MutualExclusion violated, 10 states: the documented residual |
| `ApprovalRefreshFlock_mixed.cfg` | an older copy starts a run while a new one holds the flock | MutualExclusion violated, 5 states: the documented mixed-version residual (the older copy does not see the flock) |

## device-lock

`skills/orchestrate/scripts/device-lock.sh`: the lock file `<path>` (pid, time, name, token,
start), read and written by `claim` and `release` under the guard `<path>.guard`, a mkdir mutex
with a pid file that is broken when that pid fails `kill -0`, and removed by `rm -rf` in the
EXIT trap (before #503); with `FlockGuard`, the fix of #503 for agents not in `Old` (a flock,
then that directory with pid and start files, judged by its holder's liveness; see the module
header). `check` reads the lock without the guard. Three agents each claim once, check, run a
device command and release, by token or by name (`RelModes`); each device-lock.sh run has its own
PID (the guard's owner). Death kills an agent and its run at any step. `NoPid` makes every claim
`--no-pid`; `LockAging` lets a lock grow older than `--stale-hours`; `SharedName` gives all agents
one `--name`. Not modelled: `record`, and the device probes of `check`. Times are with
`TLC_WORKERS=1` (16 workers: 1 to 14 s each); state counts are of the shortest trace.

| Configuration | Question | Result |
|---|---|---|
| `DeviceLock.cfg` | deaths, a dead run's guard or dead agent's lock, no PID reuse | MutualExclusion violated, 28 states (29 s) |
| `DeviceLock_nodeath.cfg` | nobody killed, guard free at the start | MutualExclusion violated, 45 states (6 s): a run that exited normally is "dead" too |
| `DeviceLock_check.cfg` | can two agents run a device command that `check` allowed? | UseExclusion violated, 40 states (111 s) |
| `DeviceLock_release.cfg` | can a release by token or name remove the lock of another agent that holds it? | NoForeignRelease violated, 40 states (100 s) |
| `DeviceLock_nopid.cfg` | claims with `--no-pid` | MutualExclusion violated, 28 states (21 s): the guard does not depend on `--pid` |
| `DeviceLock_pidreuse.cfg` | PIDs reused (2 agents): does any read_lock verdict call a dead agent's lock live? | passes (1,468,560 states, 31 s); without the start-time comparison it fails in 8 states, so the start time is what catches reuse |
| `DeviceLock_guard.cfg` | can a guard left by a dead run always be broken? | DeadGuardBreakable violated, 3 states: killed between the guard's mkdir and its pid write, wedged until someone removes the guard by hand |
| `DeviceLock_guard_pidreuse.cfg` | the same, with PID reuse | DeadGuardBreakable violated, 2 states: wedged while the unrelated process that took the PID lives (no start time on the guard) |
| `DeviceLock_sharedname.cfg` | two agents with one `--name` | NoForeignRelease violated, 30 states: by design, one name is one holder |
| `DeviceLock_flock.cfg` | the fix of #503 (`FlockGuard`): a flock on `<path>.flock`, then the old guard dir as old copies expect; deaths, every kind of leftover guard dir, a dead agent's or an empty lock | passes all six properties, GuardExclusion included (536,952 states, 12 s); without the flock (the dir alone) GuardExclusion fails in 18 states |
| `DeviceLock_flock_pidreuse.cfg` | the fix with PID reuse (2 agents), a leftover new-format or pid-less guard dir | passes all six properties (865,072 states, about 23 s) |
| `DeviceLock_flock_mixed.cfg` | agent 1 runs the old script, 2 and 3 the fix; nobody killed | MutualExclusion violated, 53 states: the residual. The old copy's out-of-date `kill -0` verdict leads to its `rm -rf` of a new run's guard. The same race exists between two old copies |

## The #507 models

Five models, one per script, written as the ones above: one step per file-system operation or
test of a value read earlier, paths resolved when the step runs, dirs named by their maker, a
Ghost that died before the model starts, and age as a flag that may turn on for a dead maker's dir
(or, with `Stall`, any). None models PID reuse. Run them with
`models/mkdir-lock/check.sh models/<dir>/<config>`. The `violation` rows are the scripts as they
are on main: known bugs found by #507, recorded and not fixed here (hold-lock's two are fixed:
#521, #522; slots-lock's three: #524; merge-sensitive-lock's: #525). Times and state counts are
with `TLC_WORKERS=1`; every configuration takes a few seconds or less.

### lane-claim-lock

`LaneClaimLock.tla`: `with_lock` of `lane-claim.sh`, as fixed by #520. The lock is a kernel flock
on `.lanes.flock` and, held under it, the directory `.lanes.lock` with the holder's pid and start
time (older copies wait on the directory). A run that holds the flock and finds the directory
judges it the way `device-lock.sh` judges its guard (the protocol of `DeviceLock_flock.cfg`, and of
`approval-refresh.sh`'s `ApprovalRefreshFlock.cfg`): busy while the pid lives with the same start time, or while it
has no pid and is under 10 minutes old; else it re-reads pid and start, removes the directory only
when they are unchanged, and runs mkdir again at once. Only the flock holder judges or removes, so
two waiters never both break it, and a live holder's lock is never broken however long it holds
it. The EXIT trap removes the directory only while its pid and start are the run's own. The
command's children run with fd 9 closed, so a gh read left running by a killed holder never keeps
the flock (the question of `FlockLock_inherit_orphan.cfg`; tested in `lane-claim-gaps.bats`, not
modelled here). Before the fix (#507), with the directory alone and the 5-minute rule,
`LaneClaimLock.cfg` failed MutualExclusion in 10 states and `LaneClaimLock_stall.cfg` in 7; putting
that rule back into this model (no flock, busy only while under the age limit, no re-read) fails
MutualExclusion in both again (18 and 13 states). Not modelled: PID reuse (the start time compare of
`device-lock/`), and an older copy (no flock), which can overlap a new run before its pid write; its age-based
`rmdir` fails on a new holder's non-empty `.lanes.lock`, so it cannot break one, but it also cannot
clear a dead new holder's and exits 4 until a new copy runs (the mixed-version residual of
`ApprovalRefreshFlock_mixed.cfg` and `_stall.cfg`). Every configuration takes a second or less with
one worker. #531 splits the removal (the release's and the break's) into its two steps, with a
kill possible between them: `Tomb = TRUE` is the script, a rename to a tombstone
`.lanes.lock.dead.*` (the path is free at once), then its removal, and the next flock holder
sweeps the tombstones left; `Tomb = FALSE` is the release before it, `rm -f pid start`, then
`rmdir`. NoStrandedLock: the dir at the path is never one whose removal a kill cut in half (a
pid-less dir that every run waits on, exit 4, for 10 minutes; DeadHolderReclaimable allows a
pid-less dir under 10 minutes, as it must for a run killed before its pid write, so it did not
see this). NoLiveSweep: a sweep never removes a live run's tombstone. An older copy does not know
tombstones: it ignores them, and its own release is still the two steps.

| Configuration | Question | Result |
|---|---|---|
| `LaneClaimLock.cfg` | deaths, a dead run's lock (with or without its pid) at the start, no holder over 10 min | passes MutualExclusion, NoLiveBreak, DeadHolderReclaimable, NoStrandedLock and NoLiveSweep (14,333 distinct states) |
| `LaneClaimLock_nodeath.cfg` | nobody killed, no holder over 10 min | passes (80 distinct states) |
| `LaneClaimLock_stall.cfg` | a live holder runs over 5 (and 10) minutes (it reads every open PR through gh-budget.sh's pacing) | passes MutualExclusion and NoLiveBreak (116 distinct states) |
| `LaneClaimLock_twostep.cfg` | the release before #531 (`Tomb = FALSE`), deaths, the lock free at the start | NoStrandedLock violated, 7 states: a run removes its pid and start and is killed before its `rmdir` |
| `LaneClaimLock_noflock.cfg` | the same break with the directory alone (`Flock = FALSE`), nobody killed | NoLiveBreak violated, 15 states: two waiters both judge the dead lock and re-read it unchanged; the first removes it and takes the path, then the second removes that new lock (the race of #520) |

### hold-lock

`HoldLock.tla`: `hold.sh`'s lock and the hold file it guards, for one PR, as fixed by #521 and
#522. The lock is a kernel flock on `holds.flock` and, held under it, the directory `holds.lock`
with the holder's pid and start time (older copies wait on the directory). A run that holds the
flock and finds the directory judges it the way `device-lock.sh` judges its guard (the protocol
of `DeviceLock_flock.cfg`, and `approval-refresh.sh`'s, `ApprovalRefreshFlock.cfg`): busy while
the pid lives with the same start time, or while it has no pid and is under 10 minutes old; else
it re-reads pid and start and removes the directory only when they are unchanged. Only the flock
holder judges or removes, so two waiters never both break it. The processes are `add` of a met or
an unmet hold, and `check --release`, which reads and judges with no lock and then, holding it,
releases a hold only when the PR's row is still the one it judged. Before the fix (#507),
`HoldLock_release.cfg` failed ReleasesOnlyMet in 9 states and `HoldLock_wedge.cfg` failed
DeadHolderReclaimable in 3. Not modelled: PID reuse (the start time compare of `device-lock/`),
and an older copy (no flock), which can overlap a new run, and whose `holds.lock` held over
10 minutes is taken for dead: the mixed-version residual of `ApprovalRefreshFlock_mixed.cfg` and
`_stall.cfg`. Every configuration takes 7 s or less with one worker. The removal is split as in
`lane-claim-lock/` (#531): `Tomb`, the tombstone `holds.lock.dead.*`, NoStrandedLock and
NoLiveSweep.

| Configuration | Question | Result |
|---|---|---|
| `HoldLock.cfg` | every role, starting hold and leftover lock (none, a dead holder's with or without its pid), deaths | passes MutualExclusion (786,830 distinct states) |
| `HoldLock_release.cfg` | nobody killed: does `check --release` release only a hold whose condition is met? | passes (8,627 distinct states); with the old `release_one` (any row of the PR is released) ReleasesOnlyMet fails |
| `HoldLock_wedge.cfg` | deaths, a dead holder's lock at the start: does a run ever exit 4 when no live process holds the lock? | passes DeadHolderReclaimable, NoStrandedLock and NoLiveSweep (18,164 distinct states) |
| `HoldLock_break.cfg` | the stale break with deaths and three waiters at a dead holder's lock | passes MutualExclusion, NoLiveBreak, ReleasesOnlyMet, DeadHolderReclaimable, NoStrandedLock and NoLiveSweep (538,117 distinct states) |
| `HoldLock_twostep.cfg` | the release before #531 (`Tomb = FALSE`), deaths, the lock free at the start | NoStrandedLock violated, 7 states: a run removes its pid and start and is killed before its `rmdir` |
| `HoldLock_noflock.cfg` | the same break with the directory alone (`Flock = FALSE`), nobody killed | NoLiveBreak violated, 15 states: two waiters both judge the dead lock and re-read it unchanged; the first removes it and takes the path, then the second removes that new lock (the race of #520 and #523) |

### shared-build-lock

`SharedBuildLock.tla`: `lock_take` and `lock_release` of `shared-build.sh`, as fixed by #523 and #538. The
lock is a kernel flock on `<key>.flock` and, held under it, the directory `<key>.lock` with an
owner file (pid, start time, lane; older copies wait on the directory). Both are held for the whole
build, and the build command runs with fd 9 closed. A run that holds the flock and finds the
directory judges it the way `device-lock.sh` judges its guard (the protocol of `DeviceLock_flock.cfg`,
and of `lane-claim-lock/` and `hold-lock/`): busy while the pid lives with the same start time, or
while it has no pid and is under 1 minute old; else it re-reads pid and start, removes the
directory only when they are unchanged, and runs mkdir again at once. Only the flock holder judges
or removes, so two waiters never both break it (race A), and a waiter never acts on a pid read
before the lock changed hands (race B): while a live lane builds, nobody else holds the flock, so
nobody judges. A live holder's lock is never broken, however long its build runs (the old 2-hour
`ORCHESTRATE_SHARED_BUILD_MAX_AGE` break is gone; waiters exit 75 at `--wait`). The release removes
the directory only while its pid and start are the run's own. A build left running by a killed lane
never keeps the flock (the question of `FlockLock_inherit_orphan.cfg`; tested in
`shared-build.bats`, not modelled here). Before the fix (#507), `SharedBuildLock.cfg` failed
MutualExclusion in 13 states and `SharedBuildLock_nodeath.cfg` in 14; putting the old logic back
into this model (no flock, no re-read) fails MutualExclusion in both again (17 and 18 states). Not
modelled: PID reuse (the start time compare of `device-lock/`), the finished-build check (it only
ends a run early), and an older copy (no flock), which reads the new owner's line 2 (a start time)
as no build start, so it breaks a new holder's lock only when its pid is gone, but can still race
another older copy as before. Every configuration takes a second or less with one worker. The
removal is split as in `lane-claim-lock/` (#538, after #531): `Tomb`, the tombstone
`<key>.lock.dead.*`, NoStrandedLock (here a pid-less dir waited on for a minute, exit 75 at
`--wait`) and NoLiveSweep. Besides a run that takes the flock, the prune sweep (`_sb_flocks` in
`_build_dirs.sh`) removes the tombstones of a key whose build and lock are gone, holding the
flock for a moment (`Prune`); without the flock it would fail NoLiveSweep, which is what an older
prune, taking a tombstone for a build with no completion marker, can do: the live run's `rm -rf`
then finds its tombstone gone, and nothing else changes.

| Configuration | Question | Result |
|---|---|---|
| `SharedBuildLock.cfg` | deaths, a dead run's lock (with or without its pid) at the start, no stall | passes MutualExclusion, NoLiveBreak, DeadHolderReclaimable, NoStrandedLock and NoLiveSweep (14,333 distinct states) |
| `SharedBuildLock_nodeath.cfg` | nobody killed, lock free at the start | passes MutualExclusion, NoLiveBreak and NoLiveSweep (80 distinct states) |
| `SharedBuildLock_twostep.cfg` | the release before #538 (`Tomb = FALSE`), deaths, the lock free at the start | NoStrandedLock violated, 7 states: a run removes its owner file and is killed before its `rmdir` |
| `SharedBuildLock_noflock.cfg` | the same break with the directory alone (`Flock = FALSE`), nobody killed | NoLiveBreak violated, 15 states: two waiters both judge the dead lock and re-read it unchanged; the first removes it and takes the path, then the second removes that new lock (race A of #523) |

### slots-lock

`SlotsLock.tla`: `_slots.sh` with a one-slot pool (an exclusive class, boot or heavy), as fixed by
#524. It covers `slot_lock`: a kernel flock on `POOL/.lock.flock` (fd 8; fd 9 is the flock of
`shared-build.sh`, `hold.sh` and `main-sync.sh`), kept across its rounds once held, and under it
the directory `POOL/.lock` with this process's start and pid. Only the flock holder judges the
directory: a pid that lives is busy, a pid-less dir is busy until over 1 min old; otherwise it
re-reads pid and start and, only if unchanged, removes the files and `rmdir`s the dir. It also
covers `slot_try`'s sweep and claim (`mkdir`, then the holder file linked in) under that lock,
`slot_unlock` (the dir while it is its own, then fd 8 closed, so the command never holds the
flock), `slot_release` (no pool lock), and a waiter's exit at its deadline. The sweep's verdict and
its `mv` are still separate steps: they are safe because every process that makes or moves a slot
dir holds the flock, and `slot_release` removes only its own live claim, which no sweep judges
stale. Not modelled: older copies (no flock; a lock with a pid and no start, which the new code
breaks by age, over 1 min, as the old code did). With `Flock = FALSE` the flock excludes nobody:
the directory alone (evidence). The pool lock's removal is split as in `lane-claim-lock/` (#531):
`Tomb`, the tombstone `POOL/.lock.dead.*`, NoStrandedLock (here a pid-less dir waited on for a
minute) and NoLiveSweep.

| Configuration | Question | Result |
|---|---|---|
| `SlotsLock.cfg` | deaths, a dead wrapper's lock (with or without its pid) and slot at the start | passes SlotExclusion, PoolLockExclusion, NoLiveBreak, NoStrandedLock and NoLiveSweep (277,054 distinct states, about 3 s). Before #524 (no flock, no re-read) SlotExclusion failed in 26 states: two processes held the pool lock, both judged the dead slot stale, and the second swept the first's new claim. With `Flock = FALSE` and the re-read it still fails (NoLiveBreak in 14 states, SlotExclusion in 32) |
| `SlotsLock_clean.cfg` | nothing left at the start, deaths | passes the same five (42,771 distinct states). Before #524 SlotExclusion failed in 31 states; with `Flock = FALSE` it fails in 39 (NoLiveBreak in 18) |
| `SlotsLock_nodeath.cfg` | nobody killed: is the pool lock exclusive, and is a live holder's never broken? | passes (2,558 distinct states). Before #524 PoolLockExclusion failed in 18 states (an out-of-date `kill -0` verdict); with no flock and no re-read it fails in 23. The re-read alone (no flock) also passes here, since a pid read can go stale only when its holder released |
| `SlotsLock_nodeath_slot.cfg` | nobody killed: is the slot exclusive? | passes (2,558 distinct states): with no stale slot, the slot's own mkdir keeps it exclusive |
| `SlotsLock_deadslot.cfg` | a killed wrapper's slot at the start, nobody else killed | passes (2,585 distinct states): the first lock holder sweeps it |
| `SlotsLock_twostep.cfg` | the pool lock's release before #531 (`Tomb = FALSE`), deaths, nothing left at the start | NoStrandedLock violated, 11 states: a process removes the pool lock's pid and start and is killed before its `rmdir` |
| `SlotsLock_noflock.cfg` | the same lock with the directory alone (`Flock = FALSE`), a dead wrapper's lock and slot, nobody else killed | SlotExclusion violated, 35 states: two waiters both judge the dead lock and re-read it unchanged; the first removes it and takes the path, the second removes that new lock, both judge the dead slot stale, and the second's `mv` moves the first's live claim |

With the flock on, `NoLiveBreak` holds by construction: only the flock holder judges, and a live holder keeps the flock, so the passing configurations do not exercise the live-holder, start-time and re-read logic. Only `SlotsLock_noflock.cfg` exercises it (review of #524).

### merge-sensitive-lock

`MergeSensitiveLock.tla`: `pr-merge.sh`'s lock on one merge-sensitive pattern,
`locks/sensitive-<cksum>`, with files pr, pattern and at, as fixed by #525. The lock is held from
before the merge-sensitive check until the run exits, across `gh pr merge`, and kept after exit 8,
9 or 10, so it stays a directory with a TTL (900 s), not a flock. Since #525 every take, judgment,
break and release runs under a short kernel flock on `sensitive.flock` (fd 7, closed for children;
the protocol of `lane-claim-lock/` and `hold-lock/`), dropped before the check and the merge. A run
holding it does mkdir; when the directory is there it reads pr and at. Another PR's lock whose at
is under the TTL is busy (exit 12). With no at, the directory's own mtime is read instead and the
lock is busy until that is TTL old. Otherwise it does `rm -rf` and mkdir again, writes pr, pattern
and at, and drops the flock. Every new run writes under the flock, so no new run ever sees a lock
half written (the bug of #525), and only one run at a time judges an expired lock, so two waiters
never both break it. `release_locks` removes a lock under the flock, only when pr is this PR.

Before #525 (`_noguard`) a missing at read as 0, always expired: run 2 read run 1's lock between its
pr write and its at write, removed it, and both merged over the pattern. Fixing only the at rule
is not enough (`_noflock`): two waiters both judge a dead run's expired lock, and the second removes
the first's new lock. The flock alone is enough for new runs (with the at rule of before #525 and
the flock, the `MergeSensitiveLock.cfg` question passes, 113,451 states); the mtime rule is for an
at-less lock that an older copy (no flock) is still writing, which is not modelled. With a merge
over the TTL (`Stall`), a live holder's lock is taken over by design, and MutualExclusion fails
(17 states; not a configuration). `_reclaim` and `_busynoat` show the passing configurations are
not vacuous: a dead run's lock (kept, or at-less and TTL old by mtime) is broken and a run merges,
and a fresh at-less lock is judged busy. Every configuration takes under 2 s with one worker.

| Configuration | Question | Result |
|---|---|---|
| `MergeSensitiveLock.cfg` | deaths, a kept or at-less lock at the start, 3 runs | passes (104,678 distinct states): MutualExclusion and NoLiveBreak hold |
| `MergeSensitiveLock_nodeath.cfg` | nobody killed, 3 runs | passes (2,687 distinct states); before #525 (2 runs) MutualExclusion failed in 12 states |
| `MergeSensitiveLock_noguard.cfg` | evidence: the script before #525, nobody killed, 2 runs | MutualExclusion violated, 16 states: run 2 reads run 1's lock between its pr and at writes, the missing at counts as expired, and both merge |
| `MergeSensitiveLock_noflock.cfg` | evidence: the at rule of #525 without the flock, a dead run's expired lock | NoLiveBreak violated, 15 states: two waiters both judge it expired; the second removes the first's new lock |
| `MergeSensitiveLock_reclaim.cfg` | reachability: is a dead run's lock ever broken, and then merged over? | NoReclaim violated (as expected), 12 states |
| `MergeSensitiveLock_busynoat.cfg` | reachability: is a fresh at-less lock ever judged busy? | NoBusyOnNoAt violated (as expected), 7 states |

## approval-refresh-rollback

`ApprovalRollback.tla` (#491): one run of `skills/orchestrate/scripts/approval-refresh.sh` in a
PR's worktree with #474's `approvals_fp` and #491's fixes, from its dirty check to the end of its
failure rollback, or to the `next:` line's `git add -- <approvals paths>` and
`git commit -- <approvals paths>` on success, with a lane writing to the same worktree at any
moment (the lock of `approval-refresh-lock/` keeps out a second run, not a lane). Paths: A (the
approvals paths as one), M (a path the base merge changes), O (a path it does not). Each has a
content in the index, the worktree and each commit's tree; commits are a log with an author (pr,
run, lane). One step per git command of the script: the dirty check (with `approvals_fp` of the
clean A read just before it), the merge (refused with nothing changed when the index or M is
dirty; or a conflict; or the run's merge commit, whose first parent becomes `reset_to`),
`merge --abort` only when MERGE_HEAD is there, the snapshots, the recheck of `approvals_fp` before
the approve command, the approve command (writes A or not; exits non-zero with `RunFail`), its
`approvals_fp` read, and the rollback's `merge --abort` (MERGE_HEAD there), `rev-parse`,
`approvals_fp` compare, `checkout HEAD -- A` with `clean`, and `reset --keep` (refused when a path
the two trees differ on has a local change; else it also unstages every other staged path). A
TERM, INT or HUP between two commands goes to the EXIT trap; its trap ignores all three before
it exits, so every later one is ignored. The lane edits, stages (`LaneStage`) and commits
(`git commit -a`, `LaneCommits`); it touches A only in the windows `ApprWindow` names: `pre`
(dirty check to the recheck), `cmd` (to the approve command's exit: the documented gap, a write
there looks like the approve command's) and `post`; with `LaneInRb = FALSE` it is quiet during
the rollback's own five steps. `Fp = FALSE` (before #474: no `approvals_fp`, no recheck, A always
restored) and `NextAddAll` are design variants kept as evidence. The git semantics were checked
against git by hand (#491; git 2.54 for the refused merge and the fast-forward). Not modelled:
untracked files beyond `clean`, the JSON list (a later check fails or not), stale-removed's `rm`
(a write of A like the command's), SIGKILL, an exit by `set -e`, the fetch and fast-forward of a
reused worktree, a base merge that fast-forwards or is already up to date (the script then resets
to the pre-merge HEAD, or not at all: a fast-forward's first parent is a base commit, so
`merge_sha^1` alone would be wrong there), the reads after the merge (the model's merge sets
`merge_sha` and `reset_to` in one step: a lane commit between the merge and
`merge_sha=$(git rev-parse HEAD)` makes `merge_sha` the lane's commit, which has no second parent,
so `reset_to` is that commit and `merged=no`: safe, nothing is reset away, but the run's merge
commit under it is neither reset nor offered for a push; the base tip is read once, before the
merge, and that SHA is merged, so a fetch moving `origin/<base>` meanwhile changes nothing), and a
conflicted merge with paths it merged cleanly (a conflict changes only M; a lane's staged O stands
for a cleanly merged path, which the merge itself stages). The approve command's own write of A
over a lane's is not counted. Invariants: NoForeignDiscard (no step of the run changes a lane's content in index or
worktree; unstaging counts), NoForeignLoss (the weaker: a lane's content is never gone from index,
worktree and HEAD's history), NoHeadPastForeign (HEAD never moves so that a lane commit leaves its
history), OnlyApprovalsStaged (the run's commits change only A; its merge only M),
RollbackCompletes (a failed run with a merge commit finishes its rollback), NoStuckMerge (no run
ends mid-merge; it holds only while no lane edit blocks `merge --abort`, see the residuals and
`_conflictstuck`). Run with `models/mkdir-lock/check.sh models/approval-refresh-rollback/<config>`;
every configuration takes about a second with one worker.

The fixes of #491, each from a counterexample in the script as of #474:

- a signal trap ignores TERM, INT and HUP before its `exit` (`trap 'trap "" TERM INT HUP; exit 143'
  TERM`, 130 for INT, 129 for HUP): before, a second signal in the EXIT trap, before rollback's
  `trap ''`, ended the trap and kept the merge commit (`_signal2`: RollbackCompletes, 6 states);
- `merge --abort` only when MERGE_HEAD is there, with no `reset --merge` fallback: before, a merge
  git refused over a lane's staged edit (no MERGE_HEAD) fell back to `reset --merge`, which dropped
  the edit (`_stagedmerge`: NoForeignLoss, 7 states);
- the rollback first runs `merge --abort` when MERGE_HEAD is there: before, a signal between a
  conflicted merge and its abort left the merge in progress (`_signalmerge`: NoStuckMerge, 10 states);
- `approvals_fp` is read just before the dirty check (A clean), not again after the merge, and
  rechecked before the approve command starts; every rollback but one during the command compares
  it: before, a lane's edit of A between the merge and the first `approvals_fp` was taken for the
  run's and restored away, and a failed merge restored A with no compare (`_pre`: NoForeignDiscard,
  13 states);
- `reset_to` becomes the merge commit's first parent (`before` after a fast-forward, the commit
  itself when already up to date): before, a lane commit between `before=$(git rev-parse HEAD)` and
  the merge was reset away (`_headrace`: NoHeadPastForeign, 15 states).

Documented residuals (git has no compare-and-swap for these; a lane writing into the worktree of a
running refresh is outside the one-writer rule anyway): a lane's edit of a conflicted path before
`merge --abort` is reset with it (`_conflictedit`); a lane's edit of A between rollback's
`approvals_fp` compare and its `checkout` is restored away (`_rbrace`); a lane commit between
rollback's `rev-parse HEAD` and its `reset --keep` is reset away (`_rbcommit`); during a
conflicted merge, a lane's edit of a path the merge staged (in git, any path it merged cleanly, not
only a conflicted one) makes `merge --abort` refuse (`Entry '<path>' not uptodate`), the rollback's
abort too, and the run ends with the merge in progress and says so (`_conflictstuck`:
NoStuckMerge; every rerun then fails the dirty check until the owner saves the edit and runs
`merge --abort`); during a conflicted merge, a lane's staged edit of a path the merge did not touch
is reset by `merge --abort` in index and worktree (`_conflictstage`: NoForeignLoss); and, as before,
a write of A while the approve command runs is taken for the command's.

| Configuration | Question | Result |
|---|---|---|
| `ApprovalRollback.cfg` | a lane edits M and O at any moment (unstaged), the command or a later check fails, one signal anywhere | passes every invariant (1,648 distinct states) |
| `ApprovalRollback_conflict.cfg` | the base merge may conflict and is aborted, a lane edits O (unstaged) | passes (168 distinct states) |
| `ApprovalRollback_post.cfg` | #474: a lane edits A after the approve command exits, quiet during the rollback's own steps | passes (172 distinct states): `approvals_fp` differs and A is kept |
| `ApprovalRollback_pre.cfg` | #491: a lane edits A after the dirty check, before the approve command | passes (42 distinct states): the recheck fails the run and the rollback keeps A |
| `ApprovalRollback_stagedmerge.cfg` | #491: a lane stages an edit of O before the merge, which git refuses | passes NoForeignLoss (178 distinct states): no `merge --abort` without MERGE_HEAD, no `reset --merge` |
| `ApprovalRollback_headrace.cfg` | #491: a lane commits between `before` and the merge, quiet during the rollback | passes NoHeadPastForeign (167 distinct states): `reset --keep` goes to the merge's first parent |
| `ApprovalRollback_signal2.cfg` | #491: two signals, no lane | passes RollbackCompletes (112 distinct states) |
| `ApprovalRollback_signalmerge.cfg` | #491: a signal after a conflicted merge, no lane | passes NoStuckMerge (82 distinct states): the rollback aborts the merge |
| `ApprovalRollback_old.cfg` | evidence: `_post` before #474 (`Fp = FALSE`, A always restored) | NoForeignDiscard violated, 14 states |
| `ApprovalRollback_addall.cfg` | evidence: `next:` as `git add -A && git commit` | OnlyApprovalsStaged violated, 13 states: the run's commit takes the lane's O |
| `ApprovalRollback_conflictedit.cfg` | documented residual: a lane edits M, conflicted, before `merge --abort` | NoForeignDiscard violated, 6 states |
| `ApprovalRollback_conflictstuck.cfg` | documented residual: `_conflict` with `LaneStage`; the lane stages O during the conflict and edits it again | NoStuckMerge violated, 14 states: both `merge --abort`s refuse, the run ends mid-merge |
| `ApprovalRollback_conflictstage.cfg` | documented residual: `_conflict` with `LaneStage`; the lane stages an edit of O during the conflict | NoForeignLoss violated, 7 states: `merge --abort` resets it |
| `ApprovalRollback_rbrace.cfg` | documented residual: `_post` with the lane also acting in the rollback; it edits A between the compare and the `checkout` | NoForeignDiscard violated, 14 states |
| `ApprovalRollback_rbcommit.cfg` | documented residual: `_headrace` with the lane also acting in the rollback; it commits between `rev-parse HEAD` and `reset --keep` | NoHeadPastForeign violated, 16 states |
| `ApprovalRollback_rolledback.cfg` | reachability: a failed run's `reset --keep` moves HEAD back | NeverRolledBack violated (as expected), 11 states |
| `ApprovalRollback_refused.cfg` | reachability: `reset --keep` refuses | NeverRefused violated (as expected), 12 states |
| `ApprovalRollback_committed.cfg` | reachability: success, and `next:` commits A | NeverCommitted violated (as expected), 12 states |
| `ApprovalRollback_kept.cfg` | reachability: `approvals_fp` sees another writer and A is kept | NeverKept violated (as expected), 13 states |
