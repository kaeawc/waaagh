# Trace validation: checking real runs against the models (#481)

The question (#481, epic #478): how do we check that the scripts behave like their TLA+ models, so
a model cannot silently drift from the code it stands for? This is the design that #488 (lock
traces) and #498 (checkable claims) build on. A prototype was run for it: a flock-protected bash
worker that emits events, and a trace spec over `models/mkdir-lock/FlockLock.tla` that TLC checks
those events against. The numbers below come from that prototype.

## The answer in short

1. **Approach: trace validation, checked by TLC** (Cirstea, Kuppe, Merz et al., 2024). The scripts
   append one JSON line per transition, and a small `Trace<Model>.tla` per model asks TLC whether
   the log is a behaviour of the model. The tla2tools.jar that CI already pins (v1.8.0, sha256
   `28db9aef…62d6f1b`) bundles the `Json` module with `ndJsonDeserialize`, so this needs no new
   tool, jar or download.
2. **Emitter: `orch_trace EVENT [KEY VALUE]...` in `_lib.sh`.** It does nothing unless
   `ORCHESTRATE_TRACE` names a file. It builds the line with bash builtins only (no jq, no date) and
   appends it with one `write(2)` under `O_APPEND`. It costs about 3.5 µs a call when off and
   about 25 µs when on.
3. **Replay: normalise, then run TLC through the existing `check.sh`.** jq renumbers PIDs to `1..N`
   and drops what TLC cannot hold. TLC then runs a `TraceAccepted` invariant that is violated
   exactly when the whole log is explained. An 8-line trace takes about 0.5 s and an 800-line
   trace about 4.3 s.
4. **Existing state:** `holds.log` and `reviews.tsv` already are event logs and can be replayed
   today. `lanes.tsv`, the `validate.sh` receipts and the `ops/*.json` journals are snapshots:
   they hold the latest state, not the history, so they need `orch_trace` calls to become traces.

## Why trace validation, not the other two

| Approach | What it checks | Fit here |
|---|---|---|
| Trace validation (Cirstea et al. 2024) | that a run's log is a behaviour of the spec | **chosen.** It is cheap to emit from bash and replays with the TLC already in CI. It checks the runs we already have (bats, CI, campaigns), races included. |
| Model-guided conformance testing (arXiv 2501.08550) | that the code follows traces the model generates | later, if at all. It needs a harness that forces a chosen interleaving on real processes, which is the controlled-interleavings research, not this one. |
| Quint `quint run --mbt` | the same as the row above, with Quint's generated traces | dropped: the owner chose TLA+ with TLC (#485), and Quint would add a 42 MB npm install and Apalache. |

Trace validation only checks the interleavings that actually happened. It does not replace the
exhaustive check: the model check covers every interleaving of the model, and trace validation
checks that the model matches the script. A trace that TLC rejects points to one of two things.
Either the script did something the model says it cannot do (a bug, or a model that has drifted),
or the event mapping is wrong. Both need a look.

## The emitter: `orch_trace`

```bash
# orch_trace EVENT [KEY VALUE]...: append one JSON line to $ORCHESTRATE_TRACE; nothing when unset.
# Values are short tokens (PIDs, paths, SHAs, verdicts); \ " newline, tab and CR are escaped.
orch_trace() {
  [[ -n "${ORCHESTRATE_TRACE:-}" ]] || return 0
  local ev=$1 kv='' v
  shift
  while (($# > 1)); do
    v=${2//\\/\\\\}; v=${v//\"/\\\"}; v=${v//$'\n'/\\n}; v=${v//$'\t'/\\t}; v=${v//$'\r'/\\r}
    kv+=",\"$1\":\"$v\""
    shift 2
  done
  printf '{"t":%s,"pid":%s,"ev":"%s"%s}\n' "${EPOCHREALTIME/./}" "$BASHPID" "$ev" "$kv" >>"$ORCHESTRATE_TRACE"
}
```

Line format: `{"t":<µs since epoch>,"pid":<emitting process>,"ev":"<event>", "<key>":"<value>"...}`.
Every value is a string except `t` and `pid`. `t`, `pid` and `ev` are reserved keys. A caller
that passes one gets a duplicate key, and jq keeps the last value, so the prototype test showed a
caller's `pid 12` silently replacing the writer's PID. #488's helper should refuse those keys.
Event names are the model's action names in lower case (`acquire`, `release`, `judge`, `break`),
so the mapping in the trace spec reads one to one.

Rules for #488:
- **One shared file per run, not one per process.** Every writer opens the file with `O_APPEND`,
  so on a local filesystem each `write(2)` lands whole at the end (not on NFS). Keep a line under
  4 KiB so that bash sends it in one `write(2)`. strace shows bash's `printf`
  sends a 581-byte line as a single `write`. 16 writers appending 3,000 lines each (48,000 lines
  of about 280 bytes) left every line whole and parseable. The file's line order is the
  validator's step order. Merging per-process files by `t` would not give a valid order: the
  clock's resolution is too coarse, and a line is written before or after its step, never at it.
- **Log after an acquire succeeds, and before a release.** Then the line order of conflicting
  steps matches their real order. A's `release` line is written while A still holds the lock,
  and B's `acquire` is written once B holds it, so A's line always comes first.
- **Log what a step observed, not just that it ran.** For an unsynchronised read (judging a pid,
  reading a token), write the observed value, for example `orch_trace judge holder 123 alive 0
  start ''`. The trace spec then requires the model's read to return that value. That pins down an
  interleaving that line order alone cannot.
- **What cannot be logged is a hidden step.** A `kill -9` leaves no line. The trace spec lets an
  unlogged action happen between two lines, but only where it can matter. In the prototype that
  means only a holder that logs nothing more may die unseen, and a waiter's death is not explored,
  so the check stays linear (below).
- **TLC integers are 32-bit.** `t` (µs since the epoch, 16 digits) does not fit, so the normaliser
  drops it. `t` is there for people reading a log and for reordering diagnostics, not for TLC.
- **Bash 3.2** (stock macOS) has neither `EPOCHREALTIME` nor `BASHPID`, and the helper above
  needs both. #488 should add a fallback: write `"t":0`, and take the PID from `$(sh -c 'echo
  $PPID')`. That costs a fork, but only while tracing is on. `$$` will not do, because a
  subshell's `$$` is its parent's PID, which would merge two writers.
- **Where it goes:** bats tests set `ORCHESTRATE_TRACE=$BATS_TEST_TMPDIR/trace.ndjson`, and CI
  uploads the files from the lock tests. Off by default everywhere else. For #498, a campaign
  that wants checkable claims sets it to `<state dir>/trace/<campaign>.ndjson`.

## Replay

1. **Normalise** (jq, one pass): keep `ev` and the fields the trace spec reads, drop `t`, and map
   each `pid` to `1..N` in order of first appearance, so a run's PIDs become the model's `Procs`:
   ```sh
   jq -s -c '(reduce (.[].pid) as $p ([]; if index([$p]) then . else . + [$p] end)) as $ids
     | .[] | . as $e | {p: (($ids | index([$e.pid])) + 1), ev: $e.ev}' trace.ndjson
   ```
   A log long enough to wrap PIDs (a campaign, not a bats test) should key on `pid` plus the
   script's start time, the same pair the locks already use to tell a reused PID.
2. **Trace spec**: `models/<dir>/Trace<Model>.tla` extends the model and `Json`. It reads the
   normalised file, sets `N` to the number of processes in it, and adds a line counter `l`. Each
   logged event is a disjunct that requires its line and the matching model action. The
   prototype's spec over `FlockLock`:
   ```tla
   EXTENDS FlockLock, Json, Sequences, Naturals, FiniteSets, TLC
   CONSTANT TraceFile
   Trace == ndJsonDeserialize(TraceFile)
   TraceN == Cardinality({Trace[i].p : i \in DOMAIN Trace})
   VARIABLE l
   Logged(e, p) == l <= Len(Trace) /\ Trace[l].ev = e /\ Trace[l].p = p /\ l' = l + 1
   TraceInit == Init /\ l = 1
   TraceNext ==
     \/ \E p \in Procs : Logged("acquire", p) /\ Try(p)
     \/ \E p \in Procs : Logged("release", p) /\ Leave(p)
     \/ \E p \in Procs : /\ pc[p] = "cs" /\ \A i \in l..Len(Trace) : Trace[i].p # p
                         /\ Die(p) /\ UNCHANGED l          \* unseen kill -9 of a holder
   TraceAccepted == l <= Len(Trace)   \* violated exactly when every line is explained
   ```
   with a generated `.cfg`: `N <- TraceN`, the model's other constants, `TraceFile =
   "<absolute path>"`, `INIT TraceInit`, `NEXT TraceNext`, `INVARIANT TraceAccepted`.
3. **Run** `models/mkdir-lock/check.sh <generated cfg>`. It already picks the spec from the
   config's name up to the first `_`. The verdict is inverted: exit 1 with `Invariant TraceAccepted
   is violated` means **accepted**, and exit 0 (no error) means **rejected**. #488's validator wraps
   this and prints `accepted` or `rejected at line K`. For a hint, TLC's "depth of the complete
   state graph search" is the number of lines explained plus one, plus any hidden steps on the
   deepest path. For the check-then-mkdir trace below it is 2, which means line 2 failed. With
   hidden steps the depth overcounts, so the validator should confirm K by checking the prefix of
   K − 1 lines (about 0.5 s a run).
   For a long trace, precompute each process's last line instead of the `\A i \in l..Len(Trace)`
   scan, which is quadratic in the trace length.

### Prototype results

A worker that takes a flock, logs `acquire`, sleeps 0 to 4 ms, logs `release` and exits, with
four started at once. "broken" replaces the flock with check-then-mkdir, the class of bug #475
fixed. TLC v1.8.0 (the CI jar), one worker, a 4-CPU cloud container. The times include the JVM's
start.

| Trace | Lines | TLC verdict | Distinct states | Time |
|---|---|---|---|---|
| flock, 4 processes | 8 | accepted | 9 | 0.55 s |
| check-then-mkdir, 4 processes | 8 | **rejected** at line 2 (a second `acquire` before any `release`) | 2 | 0.49 s |
| flock, a holder's `release` line removed (as if killed) | 7 | accepted (an unseen death) | 9 | 0.49 s |
| flock, 4 loops of 100 runs (400 processes) | 800 | accepted | 801 | 4.3 s |

The state count is the number of lines plus one: the check follows the trace without branching.
That only holds while hidden steps are limited to the ones that can explain the next line. Letting
any waiter die unseen made the 800-line trace's state space exponential, because any subset of
the 400 processes may have died.

## Overhead

Measured with bash 5.2.21 over 20,000 calls, net of an empty loop (1.2 µs an iteration):

| Call | Cost |
|---|---|
| `orch_trace` with `ORCHESTRATE_TRACE` unset | about 3.5 µs |
| `orch_trace` on, 2 key/value pairs (open, write, close of the file) | about 25 µs |
| for comparison: one line built with `jq -cn` | about 2.1 ms |
| for comparison: one `$(date +%s%N)` | about 1.3 ms |

A lock-protected section emits 2 to 6 events, which costs at most about 0.15 ms with tracing on and
about 20 µs with it off. A single `jq` or `date` fork costs 10 to 15 times that. Overhead is not a reason to keep the calls out of production paths. They
cost nothing measurable when off, so #488 can leave them in the scripts permanently.

## Which existing state already works as a trace

| State | Kind | As a trace |
|---|---|---|
| `holds.log` (`<iso>\tpr=N\theld until:... \| released ...`) | append-only, one line per hold transition, written by `hold.sh` under its flock | **yes, today.** Line order is the order of hold transitions because the writes are serialised. It has second resolution and no actor, so it is ordered by line. A short awk turns it into `{p: pr, ev: held\|released, until}` for a hold model in #492. |
| `reviews.tsv` (`iso pr verdict head note`), via `review-ledger.sh` | append-only, one row per verdict (`ship`, `fix-first`, `rethink`, `fixing`, `repairing`, `repaired`, `incomplete`) | **yes, per PR.** It carries the head SHA, so with merge events it answers #498's "merged without `ship` at its head". It is appended without a lock, but each row is one `printf` write, so rows stay whole. |
| `unreviewed-merges.tsv` (`review-gate.sh ledger`) | append-only, one row per merge on green checks without a review | yes, as merge events for the PRs it covers. |
| `ops/merge-pr<N>.json`, `ops/close-issue<N>.json` (`orch_journal`) | overwritten (temp file and `mv`); only the latest state | **no.** One endpoint per PR or issue (head, attempt, final state). It works as a final-state check, not as a sequence of steps. `pr-merge.sh` and `issue-close.sh` should call `orch_trace merge pr N head SHA state S` next to each `jset`. |
| `lanes.tsv` (`worktree branch issues files agent status`) | rewritten in place by `lane-claim.sh` | **no.** A snapshot: its invariants (no two active lanes on one branch) can be checked on it, but not its transitions. #498's "two writers on one branch" needs `orch_trace lane-claim`/`lane-set` from `lane-claim.sh` under its lock. |
| `validate.sh` receipts (`<store>/receipts/<id>.json`) | one per key, replaced by `mv`; the latest run only | **no**, but they are the evidence that events should point to. `validate.sh run` should emit `orch_trace validate key K result R receipt PATH`, so a "verified" claim in a trace can be checked against the receipt it names. |

## What #488 and #498 take from this

- **#488**: add `orch_trace` to `_lib.sh` as above, with bats tests for the escaping, the no-op
  when unset, whole lines under concurrent writers, and a bash 3.2 fallback. Emit events in the
  #486 scripts after each acquire and before each release, with the values each step observed. Add
  `Trace<Model>.tla` beside each model, plus a validator that normalises a trace, writes the cfg,
  runs `check.sh` and inverts the verdict. Its done-when (a pre-#475 scratch copy yields a rejected
  trace) is what the check-then-mkdir row above shows in miniature.
- **#498**: replay `holds.log` and `reviews.tsv` as they are, and add `orch_trace` to `pr-merge.sh`,
  `issue-close.sh`, `lane-claim.sh` and `validate.sh` for the steps that today leave only a
  snapshot. The orchestration model of #492 gets a `TraceOrchestration.tla` in the same shape as the
  one above.
