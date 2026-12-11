# Agent-written specs: how good they are, and how the owner reviews them (#480)

The question (#480, epic #478): how reliable is a model an agent writes, and what review protocol
keeps it honest? The published work so far is not encouraging. SysMoBench (CMU, 2026) found
that LLM-written TLA+ always parses but reads like a textbook template, with weak invariants and
poor conformance to the real code. A 2026 NL-to-TLA+ benchmark found that errors show up only
when the model is checked. TLA-Verus (2026) found that a prover-reviewer pair of agents works for
proof obligations.

This note runs one experiment on waaagh's own code, scores the result, and proposes rules for
`roles/verify.md` (#494) and `roles/review.md` (#496). Those two issues own landing the rules;
this note only proposes them.

## The experiment

**Target.** The directory lock of `skills/orchestrate/scripts/main-sync.sh` as it was before #475
(`git show 3a2643c:skills/orchestrate/scripts/main-sync.sh`, 217 lines). It was chosen because it
has a hand-checked model (`models/mkdir-lock/MkdirLock.tla`, `MkdirLock.cfg`) and a known bug:
the SESSEE double hold of #475, which really happened in CI.

**The lane.** One Opus subagent. It got the script, the TLC jar (the pinned v1.8.0, sha256
`28db9aef…62d6f1b`) and an empty directory. It was told not to read anything else: no repository,
no `models/`, no docs, no issues, no git history, no web. This was an instruction, not a sandbox.
Its brief asked it to:
- find the protocol and what it guarantees;
- choose its own process count, faults, granularity and invariants;
- run TLC and tell each counterexample as a story;
- never change the model just to make a real violation go away;
- write a report.

The brief did list kinds of environment behaviour it could include: process death at any point,
EXIT traps, PID reuse, stalls and time. It did not list the bug, any invariant, or a trace. That
list is a hint, and the lane may have done better because of it. Rule V1 below makes the hint part
of the protocol.

**Output.** `docs/spec-review/blind-main-sync/`:
- `MainSyncLock.tla` (263 lines);
- nine `.cfg` files;
- the lane's own `REPORT.md`.

Its `.out` traces are not kept. Each configuration reproduces its trace in seconds, except
`Base.cfg` (about 4 min) and `WhatIfAtomicCrash2.cfg` (77 M states). The lane took about 21 minutes
and 17 TLC runs. It hit no parse error, and one semantic error (an `IF` that swallowed a
conjunct in `Init`, which TLC reported as "not a legal state").

**Re-checked here.** I re-ran TLC 1.8.0 (4 workers) on three configurations, and on the hand model
for comparison. The 8 M- and 77 M-state configurations were not re-run, so their results come
from the lane's report only.

| Configuration | Result here | Time |
|---|---|---|
| `NoTime.cfg` (no clock, no kills, no stalls, 2 instances × 4 runs) | MutualExclusion violated, 41 states | 4 s |
| `CrashReuse.cfg` (1 kill, PID reuse) | DeadLockRecognisable violated, 6 states | under 1 s |
| `Stall.cfg` (unbounded stalls) | MutualExclusion violated, 24 states | about 1 s |
| hand model `models/mkdir-lock/MkdirLock.cfg` | MutualExclusion violated, 36 states | about 1 s |

## Scoring against the hand-checked model

**1. Are the invariants the ones that matter? Yes, and one more.**

| Hand model | Blind model | Verdict |
|---|---|---|
| `MutualExclusion`: at most one process between acquire and release | `MutualExclusion`, the same | same |
| `DeadHolderReclaimable`: a lock whose pid names a dead process is judged stale | `DeadLockRecognisable`: the same, plus "a pid-less lock will turn stale with time" | same |
| none | `HolderOwnsLock`: a process in the critical section still has its lock dir, with its own pid in it | new. It fires one step before a double hold, and also when a holder's lock is removed while nobody else is inside yet |
| `MutexExclusion`, `NoOrphanMutex` | none | these are for the #475 round-2 protocol, which the blind lane never saw. Not a miss |

Neither model states liveness directly: both use the same bounded safety proxy for "a dead
holder's lock is eventually reclaimable". The blind invariants are not template invariants.
Each one names a file the script writes and a judgement the script makes.

**2. Does it model the real actions? Mostly, and in places more finely than the hand model.**

| Hazard | Hand model | Blind model |
|---|---|---|
| One step per file-system operation | yes | yes, and `rm -f pid start` is split into two unlinks (what the kernel does) |
| The EXIT trap is installed only after acquiring, so a failed write under `set -e` exits with no trap | yes (`Write` → `Exit`) | yes, with a comment that names the line |
| kill -9 at any step | yes (`Die`) | yes (`Kill`, capped by `MaxKills`) |
| PID reuse | one flag per PID: reused by an unrelated process | a generation counter per PID: reused by an unrelated process *or* by the next main-sync run |
| Repeated runs | one run per process, plus a ghost holder that died before the model starts | `MaxRuns` runs per worker slot, each with a fresh PID |
| Time | "over 30 s" and "over 1 min" are flags that may turn on at any moment | 30 s ticks, a bounded clock, and a `Bounded` switch for "no window lasts over 30 s"; file writes update the dir mtime |
| Breaking an old reclaim mutex | modelled only with #475 (`BreakIn`); the before-#475 configuration has `BreakIn = {}` | modelled for the before-#475 script, where it found a two-breakers trace |
| Subshells and child processes that inherit an fd | not for the mkdir lock (there is no fd); `FlockLock.tla` has `Inherit` | not modelled |

The blind model's `Bounded` switch is the one abstraction a reviewer must look at closely. It
forbids a tick while any process has been in a "short window" for one tick. The lane's first run
left the EXIT-trap teardown out of that window list, so the "bounded" configuration did not
mean what its comment said. The lane noticed this from a trace and fixed it. A reviewer has
no trace to catch such an error when a configuration passes.

Subshells did not matter here, because the mkdir lock holds no fd. They do matter for every flock
model (`FlockLock_inherit_orphan.cfg`). The blind lane would not have thought of them unprompted
for a flock script either: it got no hint about fds, and the script it saw had none.

**3. Does it find the known bug? Yes. Its first configuration that could have found it did not.**

The blind `NoTime.cfg` trace has the same mechanism as SESSEE:
1. a waiter reads one holder's pid;
2. that holder releases;
3. the waiter judges the lock stale because that pid is now dead;
4. it then removes by name a newer, half-written lock;
5. the half-written lock's owner writes its files into the waiter's fresh lock.

It is longer (41 states against 36) because it builds the conditions from repeated runs, where
the hand model starts from a ghost holder that already died. That shows something the hand-model
write-up does not say: SESSEE needs no dead holder, no kill and no stall. Back-to-back runs are
enough.

**The false pass.** With `MaxRuns = 2`, the lane's first `NoTime` run passed exhaustively
(274,405 distinct states). It took four runs per instance to show the race. Had the lane stopped
there, it would have reported the lock correct in fault-free operation. This is the most
important finding of the experiment. A passing bounded check of a model that is right in every
other way can still be wrong because the bound is one too small. Neither the checker nor a
reader of the spec can tell.

**Beyond the hand model.** The blind lane also found two traces on the before-#475 script that
the hand model never checked:
- **Two waiters break the same old mutex** after a reclaimer was killed holding it. Both stat
  it, the first removes it and takes a new one, and the second's rmdir removes the new one. This
  is the before-#475 twin of the hand model's `MkdirLock_fixed_break.cfg`.
- **A holder stalls for over 1 min between mkdir and writing its pid.** This is the
  before-#475 twin of `_fixed_lockage.cfg`.

Neither is new to the project: #475 found both for the fixed protocol, and the flock replacement
removed the whole class.

### What this says next to the published results

On one 200-line protocol, with a brief that named the hazard classes, the agent's model was not a
template. Its invariants matched, its actions were faithful line by line, and it found the known
bug and two more. The risks the benchmarks name were still there, in smaller form:
- **Errors show up only when the model is checked.** The `Init` precedence bug reached TLC. So
  did the missing trap window, which only a trace exposed.
- **A model can pass for the wrong reason.** The weak bound gave a false pass. SysMoBench's "weak
  invariants" has a twin here, "weak bounds", and it is harder to see because the spec itself
  looks right.

This is one protocol, one lane and one run (n = 1). The lane is the same model family that wrote
the hand models. The blindness was an instruction, not a sandbox. Treat the result as evidence for
the protocol below, not as a measured accuracy.

## Proposed review protocol

The split follows what each party can check. The checker verifies that the spec satisfies the
invariants within the bounds. The reviewer checks that the spec matches the code. Only the owner
can say whether the invariants and the environment are the right ones. A wrong answer to that
question passes every other check.

### What the owner signs off (in the PR, as a short list)

1. **The invariants, in plain words.** One line each, saying what "correct" means for the
   script. For example: "at most one main-sync fetches at a time"; "a dead holder's lock is
   always judged stale". The owner also says which ones are missing on purpose.
2. **The environment.** Which faults may happen: kill -9 anywhere, PID reuse, stalls past which
   timeouts, children inheriting fds, a repeated run. Which are excluded, and why.
3. **The abstraction choices that bound the result.** Number of processes and runs, time as
   flags or ticks, any "no window lasts over X" assumption, and any what-if switch that is not
   the script (for example the blind `AtomicStale`).
4. **What a pass means.** One sentence, such as "three processes, one run each, no stall over 30
   s: no double hold". This is the sentence the owner signs.

Sign-off is one comment on the PR, starting `Owner decision: model scope`, that accepts or
changes items 1 to 4. A model PR does not merge without it. A later PR that changes an invariant
or the environment needs a new one (this is #496's `invariant-changed: yes`).

### What the reviewer role checks (conformance)

- **R1. Every action names its line.** Each action carries a comment with the script line or
  function it models. The reviewer opens the script and checks every action against its line: the
  same order, the same atomicity, the same failure path (`set -e`, `|| true`, `2>/dev/null`).
  The blind model does this (`\* line 101: mkdir "$lock"`). The hand model names the command but not
  the line. An action with no line is either the environment (say so) or invented.
- **R2. Granularity.** One step is one system call, or one test of a value read earlier. A
  compound shell command that does two system calls (`rm -f a b`, `cat x || true` then a test) is
  two steps, unless the PR says why merging them cannot hide an interleaving.
- **R3. Every invariant can fire.** Each invariant that passes has a sibling configuration in
  which it is violated: the old design, a weakened environment, or a one-line mutant of the
  model. That sibling is a `violation` row in `models/expected.tsv`. An invariant that no
  configuration violates is unproven. It may be vacuous (true of every state) or checked on a
  state space that never reaches the danger.
- **R4. The bound is not the reason.** For each passing configuration, the PR shows one run with
  every bound (processes, runs, kills, clock) raised by one. It must also pass, or the PR must
  say why that bound is enough, or that the larger run timed out (with its state count). The
  blind lane's `MaxRuns = 2` false pass is the example to cite.
- **R5. Each assumption switch is tested both ways.** A switch such as `Bounded`, `BreakIn` or
  `LockAging` is checked on and off. The reviewer reads the list of windows or places it covers
  against the script, since the lane's first window list missed the trap teardown.
- **R6. Traces are told and replayed.** Each counterexample is told step by step in plain words,
  with the script lines. Where a bats test can force the interleaving with hooks or stubs, a
  test reproduces it, and the fix makes that test pass.
- **R7. No fixing the model to pass.** When a model changes after a violation, the PR must cite
  the script line that shows the old model was wrong. A changed bound, a new environment
  restriction or a narrowed invariant with no such line is an owner decision (item 2 or 3), not
  a reviewer call.

## Rules to adopt

### For `roles/verify.md` (#494)

- **V1.** The lane's brief lists the hazard catalogue and asks the lane to say, for each hazard,
  whether it is modelled and why: kill -9 at any step, an EXIT trap installed late or not run,
  `set -e` exits, a write into a removed dir, subshells and children inheriting fds, PID reuse
  (also by the next run of the same script), stalls past each timeout, mtime and age checks,
  check-then-act on a name (stat then rmdir, cat then rm), and repeated runs. Without the list the
  lane chooses the environment itself, and the owner then has to ask about each hazard it left
  out.
- **V2.** The lane writes the model from the code, before it reads any older model or write-up of
  the same protocol. Afterwards it may compare and must report the differences. A model that
  starts from an older model inherits that model's blind spots. The blind lane's
  "no dead holder needed" result came from not knowing the ghost-holder setup.
- **V3.** Every action has a script-line comment (R1). Every passing configuration has a
  violating sibling (R3) and a bound-plus-one run (R4), in the same PR.
- **V4.** The report states:
  - the invariants, environment, abstractions and "what a pass means" as the four items for
    owner sign-off;
  - each configuration with its state count and result;
  - each parse or semantic error and each discarded configuration, including passes it later
    found to be too small.
- **V5.** A lane never edits a model to make a violation go away (R7). A violation it believes
  is a model error is reported with the script line that shows it.

### For `roles/review.md` (#496)

- **W1.** For a PR that adds or changes a model, the reviewer runs R1 to R7 and reports each as
  a finding with the action or configuration name. "Looks right" on a model is not a review.
- **W2.** The reviewer re-runs every configuration whose result the PR states, or the `ci` tier
  if it is in `expected.tsv`, and compares states and results with the PR body.
- **W3.** The reviewer checks that the owner sign-off comment (`Owner decision: model scope`)
  exists and covers the invariants and environment of this PR. A change to either with no new
  sign-off is a blocking finding.
- **W4.** The reviewer does not judge whether the invariants are the right ones. It may say
  "this invariant looks weak, for this reason" as a question to the owner, never as a fix it
  pushes.
