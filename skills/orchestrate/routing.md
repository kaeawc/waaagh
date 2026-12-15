# Issue routing — exactly one route per actionable issue

A campaign that runs both local lanes (on the owner's machine, with devices) and cloud lanes (Linux
agents without devices) splits the tracker by **route label**, not by area. Per-area lanes let a
local lane and a cloud lane both fix the same issue; one route per issue removes that duplicate
work.

## Label schema

| Label | Meaning |
|---|---|
| `cloud-ready` | A Linux agent can finish it without a device: TypeScript, CI, scripts, docs, JVM unit tests, design or reading research |
| `needs-local:android-emulator` | Needs a local Android emulator |
| `needs-local:ios-simulator` | Needs a local iOS simulator |
| `needs-local:macos-xcode` | Needs macOS with Xcode (build, signing, Xcode-only tooling) |
| `needs-local:research` | Something must be measured locally before anyone can fix it |

A repository may use other local types: any label starting `needs-local:` is a local route. Put a
repository's own schema in `<state dir>/routes.tsv` (`<label><TAB><color><TAB><description>`);
without that file the five above are the schema.

**Bootstrap** once per repository, before the first router pass:
`"$SCRIPTS/issue-route.sh" labels --dry-run`, then without `--dry-run`. It runs `gh label create`
only for schema labels the repository lacks and never edits an existing label.

**The owner's exclusion.** An issue labelled `route:parked`, or carrying a label listed in
`<state dir>/route-exclude` (one per line, `#` comments), is never routed: `issue-route.sh` counts it
as skipped and `set` refuses it, whatever `--skip-label` says. Traveling mode honours the same file
in the store (`traveling-mode.md`, "Routing while traveling").

## The invariant

Every open, actionable issue carries **exactly one** route label. An issue labelled
`physical-device`, `needs-human`, `blocked`, `desktop`, `epic` or `needs-decision` is not actionable
and gets no route (it is skipped, not routed). Every local route also carries one comment:

> Local work needed: <what>. Type: <bug, feature, measurement…>. Requires: <device, OS or API level, setup>.

`"$SCRIPTS/issue-route.sh" status` checks it: route counts, then the `unrouted` and `multi` issues.
Run it at the start of a campaign and whenever the plan is refreshed. `unrouted` > 0 → launch the
router (`roles/router.md`). `multi` > 0 → the router fixes those first. Labels change only through
`issue-route.sh set`, which adds the new route and removes every other one in the same edit, posts
the local-work comment once, and retries through the REST API when `gh issue edit` hits a secondary
rate limit.

## Dispatch

- **Cloud dispatch takes only `cloud-ready`:**
  `"$SCRIPTS/issues-ranked.sh" --route cloud-ready --skip-in-pr --drop-blocked`.
- **Local lanes take only `needs-local:*`:**
  `"$SCRIPTS/issues-ranked.sh" --route 'needs-local:*' --skip-in-pr --drop-blocked`, and only
  types this host can serve (`--route needs-local:android-emulator`).
- **Blocked issues are dropped before ranking.** `--drop-blocked` runs `open-blockers.sh` (native
  `blocked by` links plus "Blocked by #N" lines in the body and in comments by the owner or
  the repository's App (tinkworks-bot[bot] on tinkworks, else waaagh-bot[bot]), each blocker's state looked up) and ranks a routable blocker in the place of the
  issues it gates; a planner never ranks around it by reading other comments.
- **Sweep before local lanes.** Device time is scarce, and many `needs-local:*` issues are already
  fixed on the default branch. Before the first local lane, and again about every 16 merges, run
  the local sweep (`roles/local-sweep.md`), built on `"$SCRIPTS/issue-candidates.sh" sweep`. It
  sorts the local issues into A (merged fix plus a PASS device verdict on every touched platform:
  closed with evidence), B (merged fix, only device verification left), C (still needs
  implementation) and D (unclear). Schedule B as one verify batch per platform
  (`roles/verify-batch.md`: one device, one private daemon, a list of issues, a verdict comment per
  issue) and give implementation lanes only C. One batch replaces a lane start per issue.
- **Verify on main, not implementation.** An open issue a merged PR references without closing it
  ("Part of #N", "Refs #N"), with no later result on a default-branch SHA, carries `verify-on-main`
  (`"$SCRIPTS/verify-on-main.sh" scan --apply`, run by the triage tick). It is skipped by
  `issue-route.sh` and left out of the tick's dispatch count; `verify-on-main.sh batch` groups it by
  platform label (`--platform-prefix`, default `needs-local:`) for one verification lane per
  platform (`roles/verification.md`). A main-SHA PASS already on the issue makes it `closable`,
  reported with the link for the owner; a FAIL takes the label off. The label is configurable
  (`ORCHESTRATE_VERIFY_ON_MAIN_LABEL`); nothing here closes an issue.
- **While traveling** no router runs: when the `cloud-ready` queue runs low, `travel-cycle.sh`
  hands worker-triage a capped batch of unrouted issues to route by these rules
  (`traveling-mode.md`, "Routing while traveling").
- **External agent lanes** (a hosted coding agent steered through chat) take only `cloud-ready`
  issues, through `external-lane.sh reserve`, and never one that depends on an unlanded upstream
  change: that stays local or is held (`external-agents.md`).
- **Across engines** (local lanes, Hive workers, cloud routines at once):
  `"$SCRIPTS/engine-route.sh" plan --free local=N,hive=M,cloud=K` prints one
  `assign #N <local|hive|cloud> <reason>` or `hold #N <reason>` line per open issue. It gives
  `needs-local:*` only to local and `cloud-ready` only to Hive or the cloud, keeps to the current
  milestone when the owner set an order (`<state dir>/milestone-order`), and holds an issue an open
  PR, any engine's `lanes.tsv` row (`--agent hive:<session>` / `cloud:<trigger>`) or a live cloud
  dispatch already has. It also holds an issue whose likely files (`<state dir>/issue-files.tsv`)
  overlap another claim, or would make a third writer to one registry file (merge-sensitive
  patterns: at most 2). Cloud lines carry a staggered `run_once_at`. It writes nothing: claim each
  assignment with `lane-claim.sh add --agent …`, then dispatch it.
- An unrouted issue is dispatched nowhere until it is routed. An issue whose route turns out wrong
  is re-routed with `issue-route.sh set`, never worked from both sides.
