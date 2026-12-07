# Models

Formal models of waaagh's concurrency protocols (epic #478). TLA+ checked with TLC is the chosen
language (#485); the Quint twin of the lock model is kept for the #479 comparison only.

## mkdir-lock

The directory lock of `skills/orchestrate/scripts/main-sync.sh`: mkdir the lock, write `pid`,
`start` (and, with #475, `token`), judge a lock stale (read pid, check that PID is alive, compare
its start time), reclaim a stale lock under the `<lock>.reclaim` mutex, break a mutex over 30 s
old, and release through the EXIT trap. Three processes, plus a holder that died before the run
(the lock may start out held by it). Any process may be killed at any step (no EXIT trap).
Time is not modelled: "older than 30 s" and "older than 1 min" are flags that may turn on at any
moment, which stands for "the process that made it stalled that long".

The same protocol, with small differences, is in `approval-refresh.sh` and `device-lock.sh`
(#486); the model covers main-sync.sh only so far.

| File | What |
|---|---|
| `mkdir-lock/MkdirLock.tla` | the TLA+ model; `Fixed` picks before or after #475 |
| `mkdir-lock/*.cfg` | one TLC configuration per question (below) |
| `mkdir-lock/check.sh` | runs TLC on one configuration and prints a counterexample one line per step |
| `mkdir-lock/FlockLock.tla` | the kernel flock that replaces it; `Inherit` gives children the fd |
| `mkdir-lock/mkdir_lock.qnt` | the Quint twin (no PID reuse, no 1 min lock age) |

### Running TLC

Needs Java 11 or later and `tla2tools.jar` v1.8.0 or later (the `ALIAS` trace view needs 1.8):

```sh
mkdir -p .tools/tla-1.8.0
gh release download v1.8.0 --repo tlaplus/tlaplus --pattern tla2tools.jar --dir .tools/tla-1.8.0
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
