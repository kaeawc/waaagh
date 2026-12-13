# Background subagent hygiene

Background subagents (implementation lanes, sweeps, routers, verify batches) cost Claude usage for as long
as they run and for every notification they send. Three habits keep them quiet and short: briefs
that close every loose end, stopping lanes whose work is gone, and the cheapest model that can do
the role. This extends the Mechanics rules in `SKILL.md` ("One fresh, small lane per task", "An
interim stop is not a result") and `roles/_common.md`; it does not replace them.

## What every brief says

Every role template inherits these from `roles/_common.md`; a one-off brief you write by hand
states them itself:

1. **Check the premise first.** Before any work, confirm the issue still describes the code: read
   the files it names at current `origin/<base>` and search open PRs for it. Already fixed, already
   covered by a PR, or closed: stop and report `already-done` with file:line or PR evidence. A
   premise check is cheap; a lane that implements a fixed issue is the most expensive no-op.
2. **Stop every monitor before finishing.** A subagent arms no background watch, `Monitor` or
   scheduled wake-up unless its brief says so; one that did stops each with `TaskStop` (and kills
   each PID it started) before its report. A self-armed monitor outlives the agent and keeps
   sending "waiting on its own background work" notifications after the report: one lane sent six
   such no-op notifications. Briefs that said "leave no background watches running" cut that
   noise to zero.
3. **Report in N lines.** Give the budget as a line count (`Report (at most 12 lines)`) and the
   format line by line, starting with a `STATUS:` line. Without a budget a report narrates; with
   one it is the result.

## Stopping lanes

| Situation | Action |
|---|---|
| The lane's issue closed elsewhere (a merged PR's `Fixes #N`, the owner, a bot, another lane's close) and the lane is still working | Send it a stop message (`owner-decisions.md`, "Stop lanes on close"): the issue is closed; leave the worktree as it is and report. Then `lane-claim.sh set --worktree WT --status closed`. |
| The lane's issue closed and the lane does not answer the stop message, or has nothing left to report | `TaskStop` its task. Record the lane as `closed` in `lanes.tsv`. |
| The lane's report is in, and its only later notifications come from stale monitors or background tasks it armed and never stopped | `TaskStop` the task. Do not resume it to clean up: a resume re-sends its whole context to stop a watch. Add "stop all monitors before finishing" to the brief for later lanes. |
| The lane's PR merged, or its work was invalidated (re-planned, superseded) | Stop message if it is still doing useful work you want reported; otherwise `TaskStop`. |
| An interim stop while its own gate still runs (`SKILL.md`, "An interim stop is not a result") | Nothing: wait for the final notification. This is not a stale monitor. |
| An interim stop that has lasted 30 minutes or more, and its background work is a fetch, a push or a wait (no gate is making progress), or its PR has merged since | It is stuck, not working. First save anything it left uncommitted (`git -C WT diff HEAD > <state dir>/saved-patches/<lane>-<date>.patch`, plus `git format-patch` for unpushed commits). Then `TaskStop` it. Relaunch only if its task is still open. Check this in the 20-minute lanes tick, not only when the owner notices. |

**Why lanes get stuck (2026-11-30, a 16-hour campaign):** 259 interim notices came from three causes. Briefs must close them off:
- **A git network command hangs.** An expired SSH certificate prompt or a credential prompt never returns. Make git fail fast instead (`GIT_SSH_COMMAND='ssh -o BatchMode=yes -o ConnectTimeout=10'`, `GIT_TERMINAL_PROMPT=0`, or route through `gh auth git-credential` over HTTPS).
- **A reviewer runs `git fetch`.** Hand reviewers the diff as a file and refs they can `git show`. A review never fetches.
- **A host-wide pre-push or build queue.** Under load, a lane waits 10–60 minutes for a lock. Skip build gates for pushes that only touch data or docs, since CI is the gate. Cap total local lanes, so the queue can't form.

`TaskStop` ends a task without a report, so use a stop message when the lane holds results you
still want (a partial diff, evidence); use `TaskStop` when it holds nothing but noise. Never stop
a task you did not launch.

## Notifications

Extends "An interim stop is not a result" in `SKILL.md`.

1. **Interim is never a result.** A notification that says the agent is "waiting on its own
   background work", or whose result is only a status line, gets no action; act only on the final
   report of the same task.
2. **A recorded lane is closed.** A lane whose result is already recorded (committed or pushed, PR
   opened, or its `lanes.tsv` row done) is closed. A later notification from it (for example the
   owner reopened it from its transcript) is logged and ignored, never acted on. Before treating
   any claim from it as new, check the branch head and the PR state.
3. **Do not read a tree that is still being edited.** Start no validator (or any other read of the
   tree) while the lane is still editing: a run whose tree changed mid-run is VOID. Send fix passes
   only after the validator and reviewer for the previous state have reported, or accept that
   their results are void and re-run both.

## Model choice by role

Pick the cheapest model that has done the role well; always pass `model` explicitly.

| Role | Model | Why |
|---|---|---|
| Routine implementation lane (the spec settles the outcome) | `sonnet` | It writes the code and tests itself; a fully specified change needs care, not judgment. |
| Judgment implementation lane: PR doctor, conflict lane, supersede evidence, anything the spec cannot settle | `opus` | The outcome depends on decisions the spec leaves open. |
| Premise check, validation batch, merge bot, triage tick | `haiku` | A fixed checklist and a short report: Haiku did well on premise checks and verification batches. |
| Router, local sweep, hygiene bot, rebase bot | `sonnet` | Many items and cross-item judgment (duplicates, routing, clusters). |
| Verify batch over several issues, verification | `sonnet` | Multi-issue verification batches needed Sonnet. |
| A static-analysis fix (Detekt, lint baselines) | `sonnet` at least | The rule's intent must survive; these fixes needed Sonnet. A conflict fix is judgment work: `opus`. |
| Any role that creates or deletes devices (emulators, AVDs, simulators) | `sonnet` at least, never `haiku` | Device setup and cleanup involve improvised destructive commands; a Haiku agent deleted the Android SDK (`lane-safety.md`). |
| The one independent reviewer per lane | `opus` | `SKILL.md`, "Choosing the reviewer". |
| Concept and architecture review | `fable` | `SKILL.md`, "Choosing the reviewer". |

A Haiku role that fails its checklist once is relaunched on Sonnet, and a Sonnet lane that fails
its spec twice is relaunched on Opus, each as a stated decision; neither is resumed (`SKILL.md`,
"Escalation").

## Lanes on gates and devices

Local lanes that wait on slow gates and drive devices need four more rules.
Lane briefs and role templates state them; `roles/_common.md` rules 1 and 6 carry the first two.

1. **One blocking wait per gate.** A lane runs its gate inline. When the gate must run in the
   background (a pre-push hook, a long build), the lane waits on it with ONE background command
   that blocks until the gate exits, in a single `run_in_background` call:
   `until grep -q EXIT= <log>; do sleep 30; done` (the gate's wrapper writes `EXIT=<code>` last).
   Never arm a repeating monitor, or a short monitor that is re-armed when it expires: each expiry
   wakes the lane and sends the orchestrator a "stale expiry, nothing new" report. One lane
   waiting on one slow pre-push gate sent about 30 of them, roughly 1k tokens each, with no
   information. A stopped lane is not resumed on a monitor expiry alone; the orchestrator
   treats such a notification as noise (the "Stopping lanes" table above) and waits for the
   gate's own exit.
   Device e2e loops and emulator or simulator boots are gates under this rule: they run in the
   foreground with a timeout sized to the loop, and one that won't fit in a single call is split
   into several foreground calls, never a background job plus a monitor (#671). Lanes that put
   them in the background each sent 2 or 3 interim "waiting on its own background work" notices.
2. **Confirm device ownership before acting.** The device lock records the lane's devices:
   `device-lock.sh claim --name <lane> --device <serial or UDID>` (a simulator the lane creates
   after the claim is added with `record --token <T> --device <UDID>`). Before any `adb` or
   `simctl` command the lane runs `device-lock.sh check --name <lane> --device <id>`, with
   `--avd <lane AVD suffix>` for an emulator (`adb -s <serial> emu avd name` must end with it) or
   `--simulator` for a simulator; exit 4 means the device is not the lane's: stop and report. One
   lane ran `cmd lock_settings` against another lane's car emulator and set and cleared a PIN
   there. A host whose lanes each own a device gives each device its own lock file, named in the
   brief.
3. **Open PRs ready for review.** Once the CI-verifiable work is complete, the PR opens ready for
   review, and its body lists the device evidence still missing (what to exercise, on which
   platform). A draft opened while device evidence is pending skips bot review (Claude Code Review
   does not review drafts automatically), so findings arrive late.
4. **Check blockers before dispatch.** Before launching a lane, run `open-blockers.sh <n>...`:
   it reads the issue's native `blocked by` links and any "Blocked by #N" in its body, looks up
   each one's state, and prints `<n> BLOCKED by #a #b` or `<n> clear` (exit 3 when any is
   blocked, 4 when one could not be read). An open blocker: do not dispatch; route the blocker
   first or wait. Two lanes spent a launch only to stop on an open blocker. Planners filter
   their candidates the same way first (`issues-ranked.sh --drop-blocked`).
