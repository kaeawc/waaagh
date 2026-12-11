# Forward fix: merging to main never stops

The owner's operating policy (2026-12-11), for every orchestrator: local sessions, cloud routines
and Hive workers. This file is its one statement; every other file links here instead of
restating it.

> PR CI must be green to merge. If main goes red, one worklane iterates on fixing it while the rest
> keep merging. Never stop or halt merging to main for any reason. Release cuts are made only on
> verified green main.

## The merge gate

A PR merges when its own required checks are green on its head and its review says ship
(`review-ledger.sh`; the App's `orchestrate/review` while traveling), and nothing else in
`pr-ready.sh`/`pr-merge.sh` blocks it (threads, conflicts, holds on that PR, a moved head). That
is the whole gate. The state of the default branch is not part of it:

- A red or unknown main holds no merge. `main-health.sh` still writes `MAIN_RED`, and every merge
  path still reports main's state (`main=<state>` in `travel-cycle.sh`, a `main ...` line from
  `merge-pass.sh`, `main: ...` from `merge-queue.sh`), as information for the fix lane and the
  report. `pr-merge.sh --main-fix` is accepted and does nothing; exit 4 is no longer used.
- A PR whose own checks are red never merges, main green or red. Fixing main does not lower that bar.
- Post-merge workflows (push to main) are never required checks on a PR.

## Exactly one worklane owns a red main

- The `main-red` issue is the claim. Whoever sees red first files it (`travel-cycle.sh` does this
  in traveling mode, with `cloud-triage`), or comments on the open one. A second red cause joins
  that same issue as a comment; it never gets a second issue or a second lane.
- One lane takes the issue (`lane-claim.sh add`, or the cloud worker its label starts), and
  iterates: diagnose, push a fix PR, verify, repeat until main is green. The dispatch queue already
  skips an issue that a lane or an open PR holds, so a tick never starts a second lane on it.
- Every other lane keeps working and every READY PR keeps merging. A red main is work, not an
  interrupt.
- The fix PR merges through the same gate as any PR: its own checks green and a ship review.
- A known flake re-runs once (`main-health.sh --auto-rerun`, `triage-tick.sh rerun`); a second
  failure is a real red and goes to the fix lane.

## Verify the fix on its branch, one job at a time

Every post-merge job also has its own `workflow_dispatch` workflow that runs only that job, so the
fix lane can run exactly the job that is red on its branch without the rest of the suite:

    gh workflow run <workflow file> --ref <fix branch>
    gh run list --workflow <workflow file> --branch <fix branch> --limit 1

Local lanes and Hive workers use the same command. A cloud routine has no Actions write (GitHub
answers 403), so it asks the App broker instead: `app-broker.sh dispatch --repo <repo> --workflow
<workflow file> --ref <fix branch>`, then `app-broker.sh result` with the same workflow and ref. A fix is done when that job is
green on the branch and, after the merge, on main.

## CI tiering

Measure over at least 30 days of PR runs before moving a job.

| Job | Where it runs |
|---|---|
| Fails on PRs at a useful rate, or is cheap | PR CI, a required check |
| Always green on PRs over the window | post-merge (push to main), plus its manual workflow |
| Takes more than 5 minutes and fails on fewer than 5 % of PR runs | shard it into more Linux jobs when it can be sharded; otherwise post-merge, plus its manual workflow |

PR CI stays required. Post-merge workflows are not required checks: they are what makes main
"verified green", and what the fix lane watches.

## Releases

A release never freezes merging. Cut it from a SHA whose full post-merge suite is verified green:

1. Find the newest such SHA. `main-health.sh --repo OWNER/REPO` printing `green <sha> ...` with no
   `mixed-heads` names one: every post-merge workflow's newest completed run is green at `<sha>`.
   With `mixed-heads`, or while main is red, take the newest main SHA at which every post-merge
   workflow has a completed green run (`gh run list --branch <default> --event push --commit <sha>`
   per candidate, newest first).
2. Tag and release from that SHA (`git tag <version> <sha>`, or the release workflow dispatched
   with that ref), never from whatever main is at the moment.
3. Merging goes on the whole time. `freeze.sh start` is refused (exit 4); `freeze.sh end` and
   `status` still lift and show a freeze an older copy started.

If no recent SHA is verified green, the release waits for the fix lane; merging still does not.
