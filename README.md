# waaagh

A Claude Code plugin that runs a repository's delivery loop with parallel agents: plan from the
issue tracker, implement in isolated lanes, review, merge, and verify what merged.

Every agent is a Claude subagent. Each implementation lane writes its own code and tests in its own
worktree, on Sonnet for routine work and Opus for judgment work; Haiku scouts and validates
independently, one Opus reviewer checks each lane, and the orchestrator commits and pushes.
Merging, branch upkeep, tracker hygiene and post-merge verification run as single-pass roles built
on small, tested `gh` scripts, so the expensive model reads verdict lines instead of raw API output.

## Install

```
/plugin marketplace add tinkworks/waaagh
/plugin install waaagh@waaagh
```

Then ask for it (`/waaagh:orchestrate`, or "orchestrate the open bugs in this repo").

### Update

The plugin sets no `version`, so Claude Code versions an install by commit: every merge to `main`
is an update. Pull it with `/plugin marketplace update waaagh` in a session, or
`claude plugin update waaagh@waaagh` in a shell, then start a new session. Third-party
marketplaces do not auto-update by default; turn it on under `/plugin` → Marketplaces, or with
`autoUpdate` on the marketplace's `extraKnownMarketplaces` entry in your settings.

### Requirements

- `gh` (authenticated), `jq`, `git`; `jj` is supported when the checkout is colocated
- [spectra](https://github.com/kaeawc/spectra) v0.1.2 or newer (`spectra` and `spectra-mcp` on `PATH`; a build from source also counts): every
  host-level check (load and its cause, process attribution, leftover processes, booted devices)
  comes from it, and the plugin registers `spectra-mcp` as an MCP server (`.mcp.json`). It is
  required: a script that needs it stops with a named error when it is missing. Install it with
  `brew install kaeawc/tap/spectra`, or build it from source (`make build`).
- `bats` and `shellcheck` only if you want to run the self-tests

## What is in it

| Path | What |
|---|---|
| `skills/orchestrate/SKILL.md` | The doctrine: roles and routing, isolation, briefs, evidence, the campaign loop, lane cap, merge policy, interrupts, PR lifecycle and takeover |
| `skills/orchestrate/lane-safety.md`, `hooks/hooks.json` | Lane safety contract (deletion scope, no pattern kills, never quit Simulator.app, no writes around the edit hook) and the PreToolUse hook that enforces it |
| `skills/orchestrate/subagent-hygiene.md` | Background subagent hygiene: premise-first, monitor-free, line-budgeted briefs; stop message vs `TaskStop` for closed or noisy lanes; model choice by role |
| `skills/orchestrate/roles/` | Brief templates for the standing roles: merge bot, rebase bot, hygiene bot, local sweep, verify batch, verification, implementation lane, PR doctor, conflict lane, reviewer |
| `skills/orchestrate/host-load.md` | Host load: lane admission thresholds, acting on the load's cause (Spotlight/`fseventsd`, lanes, other), the worktree budget, the `.noindex` worktree root Spotlight skips, never removing a worktree that is a live process's cwd |
| `skills/orchestrate/scripts/` | The scripts below, with stubbed-`gh` self-tests |
| `skills/travel-routines-create/`, `-refine/`, `-teardown/` | Skills to set up, change and remove a repository's four traveling-mode cloud routines (`skills/orchestrate/routines.md`) |
| `skills/orchestrate/briefs/` | The implement, repair and review briefs `cloud-dispatch.sh briefs install` writes into a repository for cloud routines and Hive workers, versioned (`versions.tsv`) and capped in size |
| `skills/hive-cloud-agent/` | Hive (hive.codes) workers as a cloud engine beside local lanes and cloud routines: setup of the `hive` MCP server, launching a worker on one issue with a self-contained brief and the learnings Brains, lane claims, handoff, investigations and scheduled jobs |
| `skills/manage-hive-worker/` | Running Hive workers: a cheap triage loop (`hive_workers`, `hive_follow` digests), what each worker state needs, surfacing questions verbatim, steering with confirmed delivery, cancel, takeover and hand-back |
| `skills/organize-hive-worker/` | Naming Hive workers by one convention and sorting them into sidebar sections, pins and archives, with a propose-then-apply bulk pass (most of it is UI-only) |
| `skills/hive-learnings/` | Keeping Hive's copies current: the waaagh operations Brain rendered from every campaign's learnings (`hive-brain.sh`), an optional operating-model Brain, the Workers standing instructions, and the spectra MCP server Hive runs in its VMs |
| `actions/app-broker/` | The App broker as a composite action. A repository's `app-broker.yml` (`app-broker.sh workflow`) pins it to the commit of waaagh's newest release tag as `tinkworks/waaagh/actions/app-broker@<sha> # vX.Y.Z`, which the repository's Dependabot bumps (the Release tag workflow cuts a tag when the action changes; `dev/release-tag.sh`), so a cloud session can have the repository's GitHub App post `orchestrate/review` or merge without ever holding the App's key |

### Scripts

| Script | Purpose |
|---|---|
| `pr-ready.sh` | One verdict per open PR: `READY`, `BEHIND` (green but behind a base that requires up-to-date branches), `WAIT`, `BLOCK` (with reasons) or `SKIP`; falls back to smaller pages when the list times out (`PR_READY_EXTRA` names PRs to classify anyway); reads over REST when GraphQL is refused |
| `pr-watch.sh` | Event-driven PR watch for a local orchestrator (#636): `watch --repo R --prs N,M` (or `--mine`) follows each PR with `gh event listen --follow` (gh 2.106+), one stream per PR up to `--cap`, re-reads the PR on every event and prints one line per change (`<repo>#<n> checks-done|merged|closed|review|conflict|pushed`), so a repeated event is harmless; a missing `gh event`, the cap or a dropped stream falls back to the bounded `pr-ready.sh --delta` poll and says so; armed under the host's Monitor, one per session. `mode` reports each repository as traveling, local-event or polling |
| `merge-pass.sh` | One merge pass over the open PRs (#411), the merge bot's steps 2-3 as a script: `main-health.sh` first (red or unknown is reported as a `main ...` line and holds nothing: `skills/orchestrate/forward-fix.md`), `supersede-label.sh pass` (duplicate open PRs labelled `superseded-candidate` and held out; its read failing is one `warn supersede` line and the pass goes on with the labelled PRs held; #556), `pr-ready.sh`, then each READY row (`<state dir>/merge-priority` numbers first, then oldest first) through `device-recheck.sh check` and `pr-merge.sh`, reading the rows again after each merge; `<state dir>/serial-groups` (`NAME REGEX` per line: PRs whose title matches merge one per pass), `--cap N` (default 8), `--max-untested N --workflow NAME` (reports the default-branch commits past the newest green run; never caps or holds merging), `--advisory-file` (passed to pr-ready.sh and pr-merge.sh), `--cancel-every N` (`cancel-stale-runs.sh --apply` every N merges), approved PRs (`review-ledger.sh shipped`) always classified, `--dry-run`; a `loops.sh heartbeat merge-pass` each pass; `merged`/`hold` lines, `refresh` rows (a PR whose only red check is `APPROVAL_CHECK` from `<state dir>/approval-refresh.env`; run `approval-refresh.sh`) and a `pass merged= held= ready= cap= untested=` summary |
| `pr-merge.sh` | Merge one PR after re-checking head, author, draft and fork state; never held by a red main (`--main-fix` is a no-op; `skills/orchestrate/forward-fix.md`); refuses a PR in the hold file (exit 14); `--admin` only in the fast path and only with evidence; merges over REST (`PUT pulls/N/merge` bound to the head) when GraphQL is refused |
| `merge-queue.sh` | Serial local merge queue (`add`, `run-once`, `status`, `retry`): merge base in (generated-file conflicts through `regen-merge.sh`, then conflicts only in registry files through `registry-merge.sh`, whose refusal parks the item with its reason, #560; a conflicted registry file that is also a generated file is parked `conflict`, never row-merged, and `git merge-tree`'s errors go to the item's log, #576), run the check command, hand off to `pr-merge.sh`; records a per-item outcome (a held PR parks as `held` and resumes on release; one whose version constant main or an earlier open PR already has parks as `blocked`, judged by `merge-sensitive.sh constants` before each base merge, since the merge would hide an equal bump, and again on `pr-merge.sh`'s stale refusal; one `pr-merge.sh` attempted nothing on because a gate was unverified parks as `held` with that reason, re-checked every pass, #575; one whose known PR carries `superseded-candidate` parks as `held` before any base merge or check, #578) and only `merged` satisfies dependents |
| `merge-sensitive.sh` | Which merge-sensitive paths a PR touches, and whether it may merge: its head contains the base, the base moved only outside the protected paths, or a merge-result check passes on base + head; `drift` lists the protected paths main moved over (#204); a PR setting a constant in `<state dir>/version-constants` is `stale` while an earlier non-draft open PR on its base sets it to the same or a higher value or main already has its value, and stays `stale` after main is merged in until its head value is above the one recorded in `version-constants.stale` (three fields a line for older copies of the script, the rival PR in the `version-constants.rivals` sidecar, both written under one lock, #573; a sidecar line counts only for an entry above the stale file's `#rivals-end` line, so an older copy re-adding a dropped entry never revives its rival, #582) and main's, the earlier PR closes unmerged (#555), or the PR drops its bump (#575); a bump that a merge of main outside the queue hid from the diff is found from the PR's own commits since its fork point (#554; walked from `--head` past GitHub's 250-commit list, an octopus read like a merge unless a constant changes in it, #575); `constants` gives the same verdict from a local worktree before the base is merged in (#449) |
| `review-gate.sh` | The owner's bot-review policy (off, review-at-head, reviewed-once, green-only) enforced by `pr-merge.sh`; Claude Code Review (`claude[bot]`) is the review bot; its budget outages detected and asked once; unreviewed-merges ledger; one `@claude review` request per window across all PRs, gating PRs first |
| `main-health.sh` | Sets or clears `MAIN_RED` (information for the one fix lane; it never stops a merge, `skills/orchestrate/forward-fix.md`) from the default branch's newest completed runs |
| `cancel-stale-runs.sh` | Unfinished pull-request runs for heads no open PR points at any more (a superseded push, a closed or merged PR), which hold runners current heads wait for (#413): a dry run (`would cancel <run> <workflow> <branch> <sha>`) unless `--apply`; push, schedule and dispatch runs and every run at an open PR's head are kept; nothing is cancelled when the open PRs, runs or closed PRs cannot be read, or 20 closed-PR pages do not reach an hour before the oldest run (exit 3); a run started at or after any close of its PR (#426) is kept |
| `ci-backlog.sh` | Sizes the Actions backlog: queued and in-progress jobs by runner label, from runs created inside a window; a run listing alone returns ghosts (runs listed as queued that completed weeks ago) |
| `triage-tick.sh` | One-call snapshot for a recurring triage tick (main health and classifier verdict, open PRs, merge-loop liveness, dispatch queue, free device slots, cron expiry, answered review threads to resolve now, host admission from `host-load.sh`, merge-loop holds past `--hold-hours` with their reasons, drafts with a ship verdict or green checks, marked ready in autonomous mode, ship-verdict PRs that are not READY with the reason) with one verdict line; one known-flake rerun per run (a full rerun, once per head, when a `needs` dependency did not succeed), merge-loop heartbeat |
| `campaign.sh` | Campaign ledger: merge mode, lane cap, merged-since-verification, pause label, `mode` (attended or autonomous; autonomous: the tick marks a reviewed draft ready) |
| `loops.sh` | Long-lived campaign loops installed in `<state dir>/bin/` (never a session scratchpad), a per-pass heartbeat in `<state dir>/loops/`, and the startup status: last pass N min ago, alive/stale/dead/ended/never, exit 3 when a loop is not running and 4 when its script is not installed |
| `tick.sh` | The tick file and the owner's standing settings (#456): `init` writes a `tick.md` skeleton and prints the one-line cron or `/loop` prompt (under 200 characters, never the plugin cache path), `set KEY VALUE --quote` replaces the `key: VALUE — date "quote"` line in `owner-settings.md` in place (`get KEY` reads it), `queue` and `device-queue` `add`/`done`/`list` keep `queue.md` and `device-queue.md` one line per item, `lint` warns (exit 1) when `tick.md` passes 60 lines, holds dated log lines or names a setting that belongs in `owner-settings.md` |
| `counters.sh` | Cumulative campaign counters in the ledger (merged, dispatched, closed, owner blockers; today and campaign total) for the tick report (`skills/orchestrate/reporting.md`) |
| `learning.sh` | Campaign learnings: one file per owner rule or procedural fix, an index in the ledger, `brief --role` for briefs, consolidation (`supersede`, `retire`), `upstream` of repo-agnostic ones as waaagh issues, and `import` of a project's Claude Code feedback memories (dry run unless `--apply`; each memory once) (`skills/orchestrate/learnings.md`) |
| `hive-brain.sh` | Every campaign's active learnings rendered as one Markdown document for a Hive Brain (global first, then per repository; refuses anything that looks like a credential), and a sync ledger (`hive-brain.json`) whose `status` says whether the Brain is stale (`skills/hive-learnings/SKILL.md`) |
| `hive-launch.sh` | Launch-time checks for a Hive worker (#459): `snapshot-record`/`snapshot-check` keep each repository's Snapshot id with the hash of the lockfiles, toolchain pins and setup files it was built from (`<state dir>/hive/snapshots.tsv`) and warn when the checkout's hash moved (rebuild it); `one-issue` refuses (exit 3) a brief naming more than one issue unless `--allow-multi`; `context-pack` renders the brief's 3 to 8 files to read first and the files to stay off from an issue's file list or body (`skills/hive-cloud-agent/SKILL.md`) |
| `issues-ranked.sh` | Open issues updated recently, priority labels and bugs first; `--route` filters to one route for cloud or local dispatch |
| `issue-candidates.sh` | Leads for already-fixed issues and duplicate titles; `sweep` sorts `needs-local:*` issues into A (closeable), B (fix merged, device check left), C (needs implementation) and D (unclear); `--drop-blocked` moves blocked C rows to a `blocked` bucket naming their blockers |
| `verify-on-main.sh` | Open issues whose fix merged in a PR that did not close them ("Part of #N"): `scan --apply` labels them `verify-on-main` (left out of the tick's dispatch count and of routing) unless a result on a default-branch SHA after the fix exists, which makes them `closable` (reported with the link, never closed) or, on FAIL, implementation work again; `batch` groups them by platform label for one verification lane each |
| `issue-close.sh` | Close an issue as fixed or duplicate, with required evidence, and log it |
| `pr-footer.sh` | Strip the harness-added `_Generated by [Claude Code](...)_` footer (and a `---` rule above it) from a cloud PR's body over REST, only when it is there and the sessions' brief says "No attribution" (`--policy auto`, or `strip`/`keep`; `--pattern`); `--cloud` checks every open `work/<N>-auto` PR (#261) |
| `review-followup.sh` | One review round per PR: classify unresolved review threads as first-round, later-round or the author's; file a later-round thread as a follow-up issue (or append it to one with the same root cause), reply `follow-up #N`, resolve it and route the issue `cloud-ready`; after the fix round, classify optional findings (yellow or purple circle, "(optional)") as `optional` and `decline` them: reply with a reason and resolve (#257) |
| `thread-resolve.sh` | Reply once (marker-keyed) on one review thread and resolve it, with readback and typed exits; over REST (`ccr/comments/<id>/resolve`) by the thread's first comment id where GraphQL is refused |
| `thread-sweep.sh` | Find review threads whose last reply links an issue or names a pushed fix or, on an optional finding, declines it (resolve-now vs repair per PR) and resolve them locally; reads over REST (`gh-rest-pr.sh thread-nodes`) when GraphQL is refused; cloud sessions reply but cannot resolve |
| `reship.sh` | Carry a `ship` verdict over base merges that bring in nothing else (#414): when every commit since the reviewed head is a two-parent merge of the base whose tree equals the clean automatic merge of its parents (whoever made it, e.g. `merge-queue.sh`'s own), it records `ship --head <head>` with the note `reship: only clean merges of BASE since R`, so the PR is not held as `review:stale`; refuses (exit 3) anything else; `--dry-run` |
| `review-ledger.sh` | Internal review ledger: `record` the orchestrator's own review verdicts (ship, fix-first, rethink), `fix` when a fix pass starts, and `repair`/`repaired`/`settle` for a repair session in flight (no merge and no ship verdict until it ends, #212); the latest non-ship verdict holds the PR on every merge path (`pr-ready.sh` SKIP `review:<verdict>`, `pr-merge.sh` exit 14, `merge-queue.sh` `held`) and in `hold.sh` until `review-ship`; `record --findings` turns a ship whose findings lack the `input-meaning:` line or, when it says `changed`, the callers section into `incomplete` (#211); a `ship` pinned `--head` still counts after GitHub update-branch merges only (`shipped`, `review:stale`, #210); `rounds` counts fix rounds per PR for the tick's `review-loop` line (#257) |
| `shipped-blocked.sh` | Approved PRs the merge loop passes over (#269): every open PR whose latest review verdict is ship but whose `pr-ready.sh` row is not READY, one `shipped-blocked #N verdict=<v> reason=<detail>` line each (e.g. `reason=threads=1`), from a fresh `pr-ready.sh` run or its saved rows (`--rows`); `triage-tick.sh snapshot` lists the same lines with a `shipped-blocked=<n>` reason |
| `approval-refresh.sh` | Refresh a PR's approval-file gate after the base moved (#441): `--pr N [--cmd '<approve command>'] [--dry-run]` (command and `APPROVALS_FILE` from `<state dir>/approval-refresh.env`); reuses the worktree on the PR head (exactly the PR head SHA, no active lane or fresh PR claim) or creates one registered as a lane, merges the base (a conflict aborts and fails), runs the approve command and reads its JSON list (truncated list: complete entries plus `truncated`; every entry unchanged: the approvals file is removed). One line `refreshed\|unchanged\|stale-removed\|failed`, then the commit and push commands (it commits nothing); exit 1 failed |
| `hold.sh` | Merge-loop holds: `<pr> until:<event> since:<iso>` lines with machine-checkable release conditions (device recheck, green main, a PR merged, an issue closed, a time, the owner); `check --release` frees the met ones, `release` edits the file and writes the log line together, `stale` names holds past N hours for the tick; `pr-ready.sh` skips held PRs, `pr-merge.sh` and `merge-queue.sh` refuse them |
| `freeze.sh` | Release freeze, retired: `start` is refused (exit 4; releases are cut from a verified-green SHA and merging never stops, `skills/orchestrate/forward-fix.md`); for a freeze an older copy started, `sweep` disarms armed auto-merges, `status` shows it, `end` re-arms them with their own method and lifts it; exit 6 with the owner action when GitHub refuses the GraphQL-only mutation (`skills/orchestrate/release-freeze.md`) |
| `device-recheck.sh` | Device-recheck hold: a PR that fixes a device-found regression (linked issue labelled `manual-test-regression`) carries `needs-device-recheck` until a device run on its current head passes; posts the result on the PR and each issue |
| `repair-writer.sh` | One writer per PR across cloud sessions (#214): `mark` posts the idempotent `REPAIR-START` marker that `cloud-dispatch.sh record --kind repair` leaves on the PR, which the implement brief checks before every push; `check` (triage tick, `repair-writers=<n>`) flags a PR under repair whose commits since the dispatch carry two writers or whose branch was force-pushed |
| `claim-check.sh` | Confirm a delegated claim (merged, open, closed, evidence comment, no device check needed) with one read of the source of truth before relaying it |
| `branch-idle.sh` | Was a PR's branch written to recently? Reads the newest commit off the base that is not a GitHub update-branch merge, not the head (#242), for "skip recently pushed PRs" guards: `idle`/`active`, last write, age |
| `issue-route.sh` | Exactly one route label per actionable issue (`cloud-ready` or `needs-local:*`): route counts and unrouted/multi-routed issues, label bootstrap, and `set` with the local-work comment and a REST fallback |
| `device-lock.sh` | Exclusive lock for emulators, simulators and attached hardware; token release, PID-reuse detection, `--no-pid`; records the holder's serials or UDIDs and `check`s ownership (AVD suffix, simctl) before device commands |
| `lane-safety.sh` | PreToolUse hook (wired by `hooks/hooks.json`) enforcing the lane safety contract on Bash calls: denies deleting protected or out-of-lane paths, pattern kills, quitting Simulator.app, shell writes outside the lane worktree, and lane writes, mutating git and edit-tool calls in the orchestrator's own checkout (`lane-forbidden`, #218); asks about backgrounded or silenced destructive commands (`skills/orchestrate/lane-safety.md`) |
| `permission-log.sh` | PermissionRequest hook (`hooks/hooks.json`, #701), off unless `WAAAGH_PERMISSION_LOG=on`: appends the time, tool and command shape (program and subcommand, never arguments) of each request Claude Code asks the owner about to a local log in the state dir, and never decides one; `report` ranks the shapes and marks the read-only ones, `suggest` prints allow rules for those as advice and never for an interpreter, shell, task runner, `env`, `xargs`, `sudo` or `gh api` |
| `pr-intake.sh`, `pr-claim.sh` | Find and claim your own open PRs across sessions |
| `validate.sh` | Run a validation command into a receipt outside the checkout; `check` says whether an independent, passing receipt for the exact current key can be reused |
| `supersede-check.sh` | Before a conflict repair: SUPERSEDED-CANDIDATE (exit 10) when the PR's issue was closed by another merged PR or its conflict hunks overlap lines later merged PRs added for that issue, with a file/hunk/PR table; `--open` reports duplicate open PRs instead: the one another names in "Supersedes #N" (claims in a cycle: one `CONFLICT` line, none superseded), else a PR whose closing issues (GitHub's closing references) a newer PR on the same base closes all of; a draft never supersedes a ready PR, and a superseder that is itself superseded is followed to the last PR of the chain (#449); read-only |
| `supersede-label.sh` | The merge pass's action on `supersede-check.sh --open` (#556): `pass` labels each duplicate open PR (both sides of a CONFLICT) `superseded-candidate`, prints `exclude <n>` for pr-ready's `--hold` and one "close #A?" line per pair for the owner, and releases a PR when the owner removes the label or its rival closed without merging (a rival that merged keeps it held: `duplicates merged PR #B`; a duplicate the owner closed is dropped silently; a newer PR joining a chain keeps the PR's hold and since, and relabelling a PR the owner released prints `relabelled <n> ...`, #578); closes nothing; one pass at a time (a flock on the records; not taken in 30 s is exit 3, #578); a failed read is exit 3 (the merge pass warns and goes on). `pr-merge.sh` refuses a labelled PR (exit 14). `report`: the labelled pairs with when each hold began, local only |
| `regen-merge.sh` | Merge the base into a branch; conflicts only in generated files are resolved by taking the base and regenerating (verified stable); anything else aborts |
| `registry-merge.sh` | Merge the base into a branch for append-mostly registries (`merge-sensitive` files): resolves conflicts where both sides only add rows (each side's block kept whole next to its related row), then stops on duplicate keys the merge introduced (TOML, JSON, Markdown tables, repeated lines), raised budget baselines and failing `registry-checks`; anything else aborts the merge (#458); `merge-queue.sh` and the rebase bot call it for registry-only conflicts (#560) |
| `lane-claim.sh` | Duplicate-work guard: refuses a lane whose issue or files an active lane or open PR already covers; keeps `lanes.tsv`; `on-issue` / `closed` name the active lanes to stop when their issue closes; `rekey` renames a lane without unclaiming it |
| `external-lane.sh` | External agent lanes (hosted coding agents steered through chat, `skills/orchestrate/external-agents.md`): `reserve` claims an issue in `lanes.tsv` before the dispatch (deduping a session still working with no PR) under a per-agent hourly cap, `bind` keys it by session ID, `release` drops it; `reconcile` against the live sessions (unknown, dead, pending) and `pool` (fewer free candidates than idle lanes) |
| `decision.sh` | Owner decisions: `record` the "Owner decision (YYYY-MM-DD): ..." comment and clear `needs-decision`, `batch` the open ones into one question with every recommendation listed, `default` takes a stated default instead of a blocking question and queues it, `defaults` lists those for the report, `steps` lists owner-only steps; with `campaign.sh close-policy` and `issue-close.sh --as completed` (`skills/orchestrate/owner-decisions.md`) |
| `relay.sh` | Peer-session relay ledger (`relay.tsv` in the state dir): `send` composes the message with the owner's words quoted verbatim and an ACK/DONE reply contract, `reply` applies a peer's ACK/DONE lines, `say` gives the exact queued / delivered / acknowledged / done wording for the owner, `check` exits 4 on messages past their window; for Hive workers, `send --hive` prints the `hive_message_session` call, `hive-ack` reads a saved follow answer, `resend` is the one resend and `hive-guard` checks a resume or a 409 relaunch (`skills/orchestrate/session-topology.md`) |
| `hive-pool.sh` | One weighted fair share of the Hive account's running-session slots across every orchestrator (#718): `beat` publishes a repository's demand to the pool directory, `share`, `free` and `report` read a saved `hive_workers` answer (or `--running` counts); `take` and `release` hold a launch token under the pool lock with a shared pacer of 20 launches a minute, and `full` backs off after "Session limit reached"; `engine-route.sh plan --free hive=auto` uses `free` (`skills/orchestrate/hive-pool.md`) |
| `gate-slot.sh`, `heavy-build-slot.sh` | Host-wide gate semaphore (default 3) with a per-repo gate environment; named exclusive classes (`--class db`, or `gate_class` in `gate-env.sh`) for checks that must never run at once, such as DB-backed suites (#396); Gradle/Xcode builds run alone with capped workers; each lane gets a private build output dir (TMPDIR, XDG cache, Xcode derived data, Gradle project cache) from `build-dirs.tsv` (`_build_dirs.sh`, overridable per repo); bounded waits, stale-holder reclaim |
| `shared-build.sh` | Verification and device lanes on one tree fingerprint build once: the first builds into a commit-keyed shared dir under a lock and writes a completion marker, the others wait (bounded) and reuse the artifacts read-only or as a copy; implementation lanes build privately; pruned to a keep count and size cap (`wt-cleanup.sh` build rows) |
| `update-pace.sh` | Pace CI-starting branch updates (#219): `run --pr N...` calls update-branch in the order given, `gate` / `record` pace other pushers (the merge queue's base merges, the rebase bot); a per-pass cap, a gap between updates and an optional host-load gate (HOLD, BACKOFF or a heavy build defers the rest to the next pass). Off unless `ORCHESTRATE_UPDATE_CAP` / `_GAP` / `_HOST_GATE` are set: set them when CI runs on self-hosted runners on the lanes' host |
| `push-verify.sh` | Push a commit (or SHA) to a branch, then verify with `git ls-remote` that the remote ref equals it; bounded retries, `--no-verify` for slow hooks after your own gates; exit 0 is the only success (#262) |
| `wt-cleanup.sh` | Conservative worktree cleanup: only clean, idle, pushed (confirmed by `ls-remote`), unprotected worktrees no process is in (cwds read again before each removal); squash- or rebase-merged lanes proven merged into the default branch (ancestor, `git cherry`, `merge-tree`, squash patch, merged PR head; a `<subject> (#N)` match is only *likely* and needs `--include-likely`), with the proof in each row; lane build dirs of worktrees that are gone; `--pr-closed`, and a worktree budget (`--max-count`, `--max-gb`, exit 3 over); dry run by default |
| `campaign-gc.sh` | Cleanup of old campaign state (#418), a dry run unless `--apply`: below the campaign's subdirectories, rebuildable build output (`node_modules`, `build`, `DerivedData`, ...), binaries (`.apk`, `.ipa`, `.app`), `.tmp` files and raw captures (`.pcm`, `.hprof`, gzipped rather than removed); never top-level ledgers, learnings, briefs or bin, a candidate with anything newer than `--older-than` (14 days), or an entry a process works in (spectra; `--apply` refuses with exit 5 when spectra cannot tell); per-category counts and sizes, the largest candidates, and every action in `campaign-gc.log` |
| `wt-session-hint.sh` | SessionStart hook (`hooks/hooks.json`): one line, `N merged, M likely merged worktrees`, from a cached `wt-cleanup.sh` dry-run report keyed by the git common dir; a missing or stale (12h) report is refreshed in a detached background process, so the hook costs a `git rev-parse` and a file read (about 20 ms) and never waits on `gh` or `git fetch`; never removes anything |
| `wt-root.sh` | The canonical lane worktree root, `~/worktrees.noindex/<repo>` (Spotlight skips `.noindex`; `WAAAGH_WORKTREE_HOME`, `ORCHESTRATE_WORKTREE_ROOT`): `path [NAME]` for `git worktree add` / `jj workspace add`, and `migrate` (dry run by default) that moves idle trees into it with `git worktree move`, or turns a whole directory into `DIR.noindex` plus a link (`--dir`, also for `.claude/worktrees`) |
| `worktree-guard.sh` | PreToolUse(Bash) hook (`hooks/hooks.json`, on for macOS): denies `git worktree add` / `jj workspace add` outside a `.noindex` directory, the lane root or a temp dir, naming the path to use; a call that names no worktree costs only the shell start |
| `worktree-create.sh` | WorktreeCreate / WorktreeRemove hook (`hooks/hooks.json`, #406): Claude Code's own worktrees (`--worktree`, `EnterWorktree`, `isolation: worktree`) are created with `git worktree add -b worktree-<name>` at `wt-root.sh path <name>` from Claude Code's default base, and removed (never forced, branch with `git branch -d`) only when they are this repository's linked worktrees below that root (or `.claude/worktrees`) on their own `worktree-<name>` branch; no hard `jq` dependency |
| `app-broker.sh` | For cloud sessions, which never hold the GitHub App's key (tinkworks-bot[bot] on tinkworks, waaagh-bot[bot] elsewhere): dispatch the `app-broker.yml` workflow to post the App's `orchestrate/review` status on a PR head, to merge at that head once it is success, to re-run a failed run once, or to start a `workflow_dispatch` workflow on a `work/*` branch or main (`dispatch`, read back with `result`, #659); `check` reads the status back; `workflow` prints the workflow a repository commits, pinned to the `tinkworks/waaagh/actions/app-broker` composite action (#268) |
| `travel-store.sh` | Traveling mode's state store: `MODE`, the one-writer `LEASE` (take, renew, release; fast-forward-only pushes) and `journal.tsv` per target repository, plus a scan for anything resembling a credential |
| `travel.sh` | The host's traveling-mode toggle: `enter` hands a campaign to the cloud (ledgers into the store after a credential scan, MODE=traveling, self-hosted runner variable off, travel guard on), `exit` takes it back (refuses a live cloud lease, restores ledgers with a backup, guard off, variable restored), `status`; a dry run unless `--apply` |
| `travel-cycle.sh` | One traveling-mode orchestrator pass (what the hourly cloud routine runs): lease, main health, settle, merge through the App broker, review/repair/dispatch labels for the worker routines, hygiene, release; `--dry-run` writes nothing |
| `routines.sh` | The four traveling-mode routines of a repository (`skills/orchestrate/routines.md`): render the `RemoteTrigger` create, update and webhook-trigger bodies from `templates/routines/`, record what was created (`routines.tsv`) for a teardown, and the labels the routines use. The `travel-routines-create`, `-refine` and `-teardown` skills drive it |
| `travel-guard.sh` | On the host, as the owner: turn the "waaagh travel guard" ruleset on for a trip (GitHub then requires the App's `orchestrate/review` on the default branch) and off on return (#268) |
| `host-load.sh` | Lane admission with attribution, read from `spectra load`: ADMIT / HOLD / BACKOFF from 1-min load vs CPUs and free memory, a third device slot only at 12 GB free, top processes by CPU and RSS tied to their worktrees, process families, and the cause (indexing, lanes, CI runner, other, idle) with the owner action (`skills/orchestrate/host-load.md`) |
| `boot-slot.sh` | Runs one simulator or emulator boot through a host-wide gate: one boot at a time, only while the 1-minute load is below 3x the CPU count, with the slot kept for a settle time |
| `gh-read.sh` | Bounded, typed GitHub reads: per-call timeout, backoff inside a time budget, Retry-After and rate-limit reset handling with a cooldown shared by local lanes; refuses writes |
| `gh-issues.sh` | Issue-side list reads (open issues, open and merged PRs) as `gh ... --json` would print them: GraphQL first, REST when GitHub refuses GraphQL (Claude Code cloud sessions), remembered for 12 hours; used by `campaign.sh status`, `issues-ranked.sh`, `issue-candidates.sh`, `issue-route.sh status` |
| `gh-budget.sh`, `gh-shim/gh` | One API pacer for every local caller: per-priority floors (high 150, normal 1000, low 2500), calls spaced until the reset from a shared `/rate_limit` cache, exit 75 to skip a pass, endpoint-scoped backoff for a 403 with headroom; the shim budgets any `gh` call (`ORCHESTRATE_GH_BUDGET=1`) |
| `gh-snapshot.sh` | One GraphQL snapshot per pass of every open PR (head, check roll-up, last review state and commit), cached per head SHA; REST per PR where GraphQL is refused |
| `gh-rest-pr.sh` | REST reads of the PR side in `gh pr list --json` shapes (open list, one PR with mergeable and check roll-up, review threads via `ccr/review_threads` as a count or as thread nodes with their comments, files, last review), used by `pr-ready.sh`, `gh-snapshot.sh` and `lane-claim.sh` when GraphQL answers 403 (cloud sessions) |
| `gh-status.sh` | Read githubstatus.com and name non-operational components; exit 4 while Pull Requests (or a named component) is down, so merges pause instead of failing |
| `job-log.sh` | One Actions job's log via the job-scoped endpoint (works while the workflow still runs), saved per run/attempt/job and excerpted, with explicit not-available outcomes |
| `failure-triage.sh` | Rerun first, reproduce second: re-run a failing PR check once when the classifier can't place it and its domain (`check-domains`) misses the diff, refuse a second rerun on the same head, keep a failure-signature store so the next occurrence is classified, and re-run in full (not `--failed`) a check whose `needs` dependency was abandoned, cancelled or skipped, flagging the runner pool when several PRs hit that within the hour; also treats a package-mirror fetch failure (apt, pip, npm, maven) as infrastructure and reports several PRs hitting it as one outage (`mirror`, `outage`) |
| `bench.sh`, `budget.bats` | Deterministic output-budget benchmarks (bytes, rows, gh calls) and their ceilings; `--timing` adds seconds and jq process counts per case; `bench.sh CASE...` runs only those cases (and the cases they need) |
| `fingerprint.sh`, `excerpt.sh` | Key validation results by tree content, command and declared environment; excerpt long logs |
| `cloud-dispatch.sh` | Cloud dispatch via run-once routines: todo queue and `cloud-sessions.tsv` ledger in the state dir, the short per-issue brief, the `RemoteTrigger create` payload with staggered `run_once_at`, create pacing with 429 backoff, the device-to-cloud fixtures check (`fixtures`, exit 5 when captured fixtures do not travel with the issue), the standard implement, repair and review briefs kept in the target repo (`briefs install`/`check`, templates in `skills/orchestrate/briefs/`), one-line `--brief-ref` prompts, a blocker check (`payload` exit 8 for a blocked issue, `queue add` warns; `--no-blocker-check`), `created` to keep only the trigger id from a create response, and stale dispatches (`stale` lists dispatches with no PR after `ORCHESTRATE_DISPATCH_STALE_HOURS`, `expire` re-queues one, capped per issue by `ORCHESTRATE_DISPATCH_CAP`), and stalled runs (`stalled --runs FILE` judges a saved `RemoteTrigger list_runs`: silent past `ORCHESTRATE_RUN_STALL_MINUTES`, stopped on a permission prompt, ended with no PR, or never fired; `payload --branch`/`--note` for the redispatch) |
| `stranded-merges.sh` | PRs merged into a stacked base after the base's own PR merged, whose changes never reached the default branch (#410): for each PR merged into a non-default base, the parent PR's merged head must contain its merge commit, else its added files are looked up in the default branch's tree (a same-named file elsewhere counts as moved); `STRANDED`, `RELANDED`, `UNVERIFIED`, `ORPHAN`, `PENDING` or `OK` per PR (exit 3 stranded, 4 unreadable) |
| `open-blockers.sh` | One blocker check before any lane or cloud dispatch: native `blocked by` links plus "Blocked by #N" body lines, each blocker's state looked up; `<n> BLOCKED by #a #b` or `<n> clear` (exit 3 blocked, 4 unreadable); `issues-ranked.sh --drop-blocked` drops blocked candidates and ranks routable blockers in their place; `issue-candidates.sh sweep --drop-blocked` and `cloud-dispatch.sh payload` use it too |

## Defaults

| Setting | Default | Override |
|---|---|---|
| Implementation lanes | 16 when the bots are idle, 12 while one works, 4 during verification; an explicit number from you wins | `ORCHESTRATE_LANES=16,12,4` |
| Verification cadence | every 16 merged PRs | `ORCHESTRATE_VERIFY_EVERY` |
| Merge mode | conservative; fast path above 20 open PRs | `ORCHESTRATE_FAST_PATH_OVER` |
| Admin merges outside the fast path | refused | `ORCHESTRATE_ADMIN_MERGE=1` |
| Pause labels | `orchestrate-pause`, `fleet-pause` | `ORCHESTRATE_PAUSE_LABELS` |
| PR author | the authenticated `gh` user, cached an hour per host in `~/.claude/orchestrate/.author` | `ORCHESTRATE_AUTHOR`, `--author`, `ORCHESTRATE_AUTHOR_TTL` (seconds, 0 = no cache) |
| Default branch | `gh api repos/OWNER/REPO`, cached an hour per host and repo in `<state dir>/<owner>__<repo>/.default-branch` | `ORCHESTRATE_DEFAULT_BRANCH_TTL` (seconds, 0 = no cache) |
| State directory | `~/.claude/orchestrate/<owner>__<repo>/` | `ORCHESTRATE_STATE_DIR` |
| Implementation lane model | Sonnet for routine, fully specified work; Opus for judgment work | tell the skill |

Repository-specific rules (advisory checks, CI classifier, device rules, forbidden test suites) are
not configured in this plugin. The skill reads them from your Claude memory for that repository
and from `<state dir>/lane-rules.md`.

## Safety properties

- Only PRs authored by the authenticated user (plus authors you name) are merged; fork-head PRs and
  drafts never are.
- A merge is refused when the head moved since it was judged (checked before the merge and bound
  server-side with `--match-head-commit`). A red default branch never stops merging: one worklane
  fixes it forward (`skills/orchestrate/forward-fix.md`).
- Admin merges need the fast path (or explicit authorization) and a logged reason.
- The hygiene bot can close issues only as fixed-by-a-merged-PR or duplicate-of-an-open-issue, with
  evidence in the closing comment; every close is logged.
- No role kills processes by pattern, and a device has one owner at a time.
- A PreToolUse hook blocks deleting `~/Library`, the Android SDK, `~/.gradle` and other protected
  roots, pattern kills and quitting Simulator.app; inside a lane worktree it also blocks deletions
  and shell writes outside the lane (`skills/orchestrate/lane-safety.md`).

## The hosted service

waaagh is becoming a service on Fly, so that orchestration doesn't stop when a Mac does. The plan:
[docs/hosted-service.md](docs/hosted-service.md). **Today it is a skeleton**, made from the
[rust-build template](docs/template.md): an HTTP server with a health check and one static page, a
database with migrations, and a background job queue. Everything above this section is the plugin,
which works without it.

How it is hosted, what a stranger can reach, and the one-time setup:
[docs/hosting.md](docs/hosting.md). Working on it: [AGENTS.md](AGENTS.md) and
[CONTRIBUTING.md](CONTRIBUTING.md).

### Quick start

```bash
cargo run -p waaagh -- serve                             # http://127.0.0.1:8080, no database
cargo run -p waaagh -- get http://127.0.0.1:8080/healthz # {"status":"ok"}
```

With Postgres, through Docker:

```bash
cargo run -p waaagh -- devup up postgres && eval "$(cargo run -q -p waaagh -- devup env)"
cargo run -p waaagh --features postgres -- serve --migrate
```

`DATABASE_URL` is the app's database. `DATABASE_URL_DIRECT` is the same database without a
connection pooler in between, for migrations and the job queue's `LISTEN`; leave it out when there
is no pooler. `sslmode` is `disable`, `prefer` (the default) or `require`.

### Commands

`waaagh --help` lists them; `waaagh <command> --help` gives the flags. Only `serve` and `migrate` matter
to the hosted service.

| Command | |
| --- | --- |
| `waaagh serve` | the server (`--database-url`, `--migrate`, `--jobs`, `--internal-addr`) |
| `waaagh migrate status\|up\|up-one\|down\|force\|list` | schema migrations (`--fake` needs no database) |
| `waaagh jobs ping\|counts\|work` | enqueue, count and run background jobs |
| `waaagh get`, `waaagh loadgen` | HTTP/1.1 + HTTP/2 client, load generator |
| `waaagh cert` | self-signed certificates for development |
| `waaagh devup up\|down\|ps\|logs\|restart\|env` | the local stack in [docker-compose.yml](docker-compose.yml) |
| `waaagh scaffold crate\|command <name>` | generate a new crate or subcommand (`--dry-run`; never overwrites) |
| `waaagh inspect --scenario steady\|bursty\|noisy` | the event bus under load, as a streaming report |

### API

The public listener (`--addr`) answers anyone. The internal one (`--internal-addr`, off by default)
must not be reachable from the internet. Any other path is a 404.

| Route | Listener | |
| --- | --- | --- |
| `GET /` | public | a static page that says what this is |
| `GET /healthz` | public | the process answers; it never asks the database |
| `GET /readyz` | internal | asks the database; 503 once shutdown starts |
| `GET /metrics` | internal | Prometheus text: request counts and latency per route (and job counters with `--jobs`) |

Errors use one envelope: `{"error": {"code": "...", "message": "..."}}`.

## Development

The plugin and its shell engine (the service: [docs/development.md](docs/development.md)):

```
shellcheck -S warning -x skills/orchestrate/scripts/*.sh skills/orchestrate/scripts/gh-shim/gh dev/*.sh
dev/test.sh                 # every suite, in parallel (-j N); or dev/test.sh path/to/one.bats
dev/test.sh --ignore-sigpipe   # the same with SIGPIPE ignored, as on GitHub's runners
dev/test.sh --bashcov-shellopts   # the same with bashcov's exported errexit/nounset/pipefail (CI runs this)
git config core.hooksPath dev/githooks   # the pre-push check, dev/pre-push.sh: only what the push affects, 120 s cap
dev/coverage.sh             # line coverage per script (needs: gem install bashcov)
dev/lane-safety-oracle.sh --cases 2000 --seed 7   # generated commands vs lane-safety.sh, allowed ones run in a sandbox (#490)
dev/lane-safety-spec.sh     # lane-safety.md's example commands are corpus rows (testdata/lane-safety/) the hook agrees with (#640); --fix-lines after a doc edit
dev/lane-safety-ast-diff.sh  # lane-safety.sh's tokenizer vs shfmt's AST over testdata/lane-safety (#641; needs shfmt, else skipped)
dev/lane-safety-mutants.sh --max 10   # weakened copies of lane-safety.sh's refusals vs its suites; survivors are untested sites (#643; all of them nightly, nightly-verify.yml)
dev/coverage.sh skills/orchestrate/scripts/job-log.bats   # only these suites: partial numbers, said so
dev/coverage.sh --changed   # only the suites naming scripts changed vs origin/main, then their floors (a lane's check: seconds to a few minutes; a full run is ~20 min)
dev/coverage.sh --check dev/coverage-floor.tsv   # floors vs the last run; CI runs them on main and on PRs that change scripts (coverage.yml)
dev/coverage.sh --shard 2/4  # one shard of the suites, balanced by dev/coverage-weights.tsv; CI runs 4 and merges them
dev/coverage.sh --merge DIR...   # add up shard resultsets into coverage/ and print the table; --weights LOG... refreshes the weights
claude --plugin-dir .
```

Every suite isolates its state under `$BATS_TEST_TMPDIR`, so suites can run in parallel; CI runs
`dev/test.sh -j "$(nproc)" --bashcov-shellopts`. The pre-push hook (`dev/githooks/pre-push`, #642) runs
`dev/pre-push.sh` on the pushed range: shellcheck on the changed scripts, the stale-model guard (a
`model-unaffected: <reason>` line in a commit message counts), the configurations of the affected
models measured at 30 s or less, the changed scripts' own suites (`X.sh` to `X*.bats`) and, when
lane-safety changed, the corpus gate (the spec lint now, the replay once it exists). A tree that passed, or one with a `validate.sh` PASS, is
skipped; past 120 s the push goes through and names what it left to CI. `WAAAGH_PREPUSH=skip` skips it. `cli-contract.bats` holds every script to the same command line: `-h`
prints exactly its header comment, and an unknown flag exits 2 before any GitHub call.

## License

Licensed under the [Functional Source License, Version 1.1, ALv2 Future License](LICENSE-FSL.md)
(FSL-1.1-ALv2): the source is available, you may use it for anything except a competing service, and
each version becomes Apache-2.0 two years after its release. Unless you explicitly state otherwise, any
contribution intentionally submitted for inclusion in this project by you is licensed the same way.
