# Controlled interleavings for bash scripts (#482)

The question (#482, epic #478): can a test control how real waaagh scripts interleave, so that a
counterexample from the TLA+ model (see [`formal-verification.md`](formal-verification.md))
becomes a deterministic bats test? #475's lane reproduced its race only by injecting a sleep
between two lines. This compares three ways to do it and recommends one for #489.

**Answer: yes, with option (a), named pause points.** This PR adds the primitive, `orch_pause`
in `_lib.sh`, and its test side, `pause_helper.bash`. `orch-pause.bats` uses them to replay a lost
update between two real bash processes. Each of the two schedules it tests gave the same result in
5 of 5 rounds, and the whole suite passed 20 of 20 runs with the 4-core host saturated.

## What the repo already does

Options (a) and (b) are both in use already, but each copy is written separately:

| Where | Kind | How it waits |
|---|---|---|
| `_slots.sh` `slot_pause` (`SLOT_TEST_PAUSE=POINT,...:DIR`), used by `slot-race.bats` | (a) named points | polls `DIR/POINT.go` every 50 ms for up to 10 s, with a `sleep` child per poll (hence its `8>&-`) |
| `hold.sh`, `lane-claim.sh`, `shared-build.sh` `bury` (`ORCHESTRATE_{HOLD,LANE_CLAIM,SHARED_BUILD}_TEST_PAUSE=DIR`) | (a) one fixed point each | polls `DIR/go` every 0.1 s for up to 10 s, with `sleep 0.1 9>&-` |
| `slot-race.bats` `shims` | (b) PATH shims | an `mv` shim that pauses on a lock dir; `cat` and `sed` shims that answer one pid read with a stale value (`LOCK_LIE`) |
| `main-sync.bats` (the three-waiter and SIGKILL tests) | (b) a `git` shim | logs `S`/`E` around `fetch`, and sleeps inside it |
| `lane-safety.sh` `WAAAGH_LANE_SAFETY_TEST_STALL` | a busy wait | stalls for N seconds; not a pause point |

So the choice is mostly which of these to standardise on, and what the shared version should
fix.

## The options

### (a) Named pause points

`orch_pause lock.read-pid` is a no-op unless `ORCHESTRATE_PAUSE=POINT[,POINT...]:DIR` names
the point. When it does, the process appends its pid to `DIR/POINT.reached` and blocks on the FIFO
`DIR/POINT.go` until the test writes a line to it. The test gives each racing process its own
`DIR`, and the order of its `pause_release` calls is the interleaving:

```bash
a=$(pause_dir a) b=$(pause_dir b)
ORCHESTRATE_PAUSE="counter.read:$a" racer.sh A & pa=$!
pause_await "$a" counter.read                  # A has read 0 and is paused
ORCHESTRATE_PAUSE="counter.read:$b" racer.sh B & pb=$!
pause_await "$b" counter.read                  # B has read 0 too
pause_release "$a" counter.read; wait "$pa"    # A writes 1
pause_release "$b" counter.read; wait "$pb"    # B writes 1: the lost update, every time
```

Design points, each tested in `orch-pause.bats`:
- **No lost release.** The FIFO is opened read-write *before* the pid is written to `.reached`,
  so a release written right after `pause_await` always finds the pipe held open (20 back-to-back
  runs, no timeout). The writer also opens read-write, so it never blocks.
- **No child while paused.** The wait is `read -t` on the FIFO, a builtin. `slot_pause` and the
  `bury` pauses start a `sleep` per poll and must remember to close the lock fd (`8>&-`,
  `9>&-`) on it. With `orch_pause` there is no child that could inherit a flock fd, which is the
  orphan-lock trace from `FlockLock_inherit_orphan.cfg`. The test checks that the paused process
  has no child and still holds its flock.
- **Bounded, and visible when it times out.** After `ORCHESTRATE_PAUSE_TIMEOUT` seconds (default
  10) it goes on and appends its pid to `DIR/POINT.timeout`. `pause_assert_no_timeout` fails a
  test whose schedule was not followed, so the test cannot quietly pass on a different
  interleaving.
- **Loops.** Each pass through a point appends a line to `.reached` and takes one release, so
  `pause_await DIR POINT N` waits for the Nth pass.
- **Death at any step.** A paused process can be `kill -9`ed at the point: the model's
  "dies here" action, done deterministically.
- **Portable.** Bash 3.2 (no `{fd}`, no `BASHPID`; it falls back to `$$`), `set -euo pipefail`,
  and bashcov's SHELLOPTS (the suite passes under `dev/test.sh --bashcov-shellopts`).

### (b) PATH shims

A shim directory placed first on `PATH`, holding stand-ins for `cat`, `git`, `mv` and so on.
Each stand-in matches its arguments and pauses, logs, lies or fails before it runs the real
command.

What it does well: no change to the script, and **fault injection**. Shims can fail a `mv`, answer
a read with a stale pid, or hang a fetch. Pause points cannot do that, and the #475 and #524 tests
need it.

Its limits for ordering:
- **It cannot see builtins.** Several lock steps never start an external command: `kill -0`,
  `[[ -d ]]`, `$(<file)`, `read`, `printf >file`, `echo >file`. The pre-#475 SESSEE trace turns on
  "B checks A's PID: dead", which is `kill -0`, so a shim cannot pause there.
- **It is tied to how a step is written.** A pause point marks a step. A shim matches a command
  line. `slot-race.bats` already shims both `cat` and `sed -n 1p` for the same pid read, because
  the script reads it both ways. A refactor from `cat` to `$(<file)` silently removes the pause,
  and the test then passes on whatever interleaving it gets.
- **It costs time on every call.** Measured here: a bash `cat` shim takes 3.1 ms per call against
  0.9 ms for `cat` itself. Every call pays it, under every process that inherits the `PATH`, and
  not only the one call being targeted.
- **It applies to every process.** All racers inherit the same shims. Targeting one process or one
  pass means extra state (`mkdir "$LOCK_LIE.used"`, `mkdir once`), and each of those is a small
  race of its own.

### (c) Antithesis or a similar tool

Antithesis runs the whole system, as container images, in a deterministic hypervisor. It explores
schedules and faults with guided fuzzing, and it can replay any run it finds exactly. FoundationDB's
simulator and TigerBeetle's VOPR get the same property differently: the program is written against
simulated I/O, time and scheduling, so a seed determines the whole run. Antithesis is a commercial
service and was not tried here.

For waaagh's scripts:
- **It does not answer the question asked.** #489 needs a test that replays *one* known trace,
  the one TLC printed. These tools find a trace and then replay that, but they do not take a trace
  as input. TLC already does the finding, against the model, in seconds.
- **The platform does not match.** It runs Linux containers. waaagh's lock code differs on macOS
  (bash 3.2, `ps -o lstart`, perl's `flock` on an inherited fd), and #470 and #475 were both
  Linux-only or bashcov-only. A hypervisor run would cover one platform. A bats test covers
  whichever runners CI uses.
- **It costs.** Images, an account and a contract, and the runs happen outside GitHub CI. A test
  in it would not run in `dev/test.sh` on a contributor's machine.
- **The simulator style is not possible here.** A seed-determined simulator needs every source of
  nondeterminism (time, scheduling, I/O) to go through one interface. Bash scripts call `date`,
  `ps`, `git` and the kernel directly.
- **Linux record-and-replay tools** (rr, Meta's Hermit) are cheaper, but they replay a run that
  already happened or make one run reproducible. They do not let a test choose an order, and they
  are Linux-only.

It could be worth looking at again as a whole-system soak test (#478's product milestone), not
as the counterexample harness.

## Comparison

| | (a) pause points | (b) PATH shims | (c) Antithesis and the like |
|---|---|---|---|
| Replays a chosen trace | yes: the order of the releases is the trace | only where every step is an external command | no: it finds and replays its own traces |
| Steps it can split | any two bash statements, builtins included | external commands only, matched by arguments | any instruction, but not chosen by the test |
| Flakiness | none seen: 20 of 20 suite runs on a saturated 4-core host. No sleeps; a missed schedule is reported as a timeout | low if each step is an external command, but a refactor can remove a pause without anyone noticing | none (deterministic), but outside CI |
| Code change to the script | one line per point (`orch_pause name`); `_lib.sh` +20 lines once | none | none to the scripts; containers and an SDK harness |
| Cost when off | 7 µs per call, measured (one `[[ ]]` on an empty variable) | none | not applicable |
| Cost when on | one FIFO per point; a release is one `printf` | about 2 ms per call of the shimmed command | a contract and a separate pipeline |
| Platforms | Linux and macOS, bash 3.2 and 5 | Linux and macOS | Linux only |
| Fault injection (failed `mv`, stale read) | no; kill at a point only | yes | yes |

## Recommendation for #489

**Use (a), `orch_pause`, for ordering, and keep (b) for faults only.**

How a TLC counterexample becomes a test:
1. Give each model action that the trace switches processes at (each context switch) a pause point
   in the script, named after the action: `orch_pause lock.chk-pid` for `ChkPid` in
   `MkdirLock.tla`. A process runs freely between points, so only the actions where the trace
   hands over to another process need one, not every action.
2. Read the trace that `check.sh` prints, one line per step (`State 26: <RelRmdir(1)> ...`). For
   each step, `pause_await` that process at that action's point, then `pause_release` it. A
   `Die(p)` step becomes `kill -9` at the point.
3. Assert the invariant on the real effect (two `S` before an `E`, a lock removed while held),
   then `pause_assert_no_timeout` on every dir, so the test passes only if the trace was followed.
4. Keep the point names and the model's action names side by side in `models/README.md`, so a
   model change shows which points to move.

Follow-ups, not in this PR: move `slot_pause` and the three `bury` pauses onto `orch_pause`, which
gives one variable and no `sleep` children; and remove the timing-based tests that #489
replaces.

## Limits

- A point splits the script between two bash statements. It cannot split the inside of one
  external command, or the kernel's own steps (an atomic `mkdir`, `rename` or `flock`). Those are
  atomic in the model too.
- Each point is one line of test-only code in production scripts. While `ORCHESTRATE_PAUSE` is
  unset it does nothing, as with `slot_pause` today.
- A test that names a point the script no longer reaches fails by timing out at `pause_await`,
  after 10 s. It does not pass silently.
