# Traveling mode — the campaign runs in the cloud while the owner's host is off

The owner travels with the host closed or offline. The triage tick, review, dispatch and merge
loop keep running, driven by one cloud orchestrator routine that runs on GitHub events and hourly. Device lanes and everything
else that needs the host pause until it returns. This file is the contract. The routine prompts
are in `templates/routines/`, and `routines.md` covers how to create, refine and tear down the
routines.

## A cloud session cannot start cloud sessions; labels can

A cloud session has no way to create or fire a routine. `/schedule` is documented as unavailable
inside one, and `RemoteTrigger` is a main-session tool: local subagents lack it too
(`roles/cloud-dispatch.md`). So the orchestrator never dispatches. It labels, and each label
starts a worker through that worker routine's own **GitHub event trigger** (#264). No secret is
involved.

- Each worker routine has an `issues` or `pull_request` event trigger on label events.
- Pull-request triggers can be filtered on labels. Issue triggers have no documented filter.
- So every worker's first step is a self-check:
  `Exit at once unless this event added the label <label>`. A run started by any other event
  ends there with no changes.

Caps to plan around:

- The minimum cron interval is 1 hour.
- At most 100 scheduled runs per hour per account.
- At most 30 fires per hour per routine. The owner accepted this cap (#264), so a burst of
  labels beyond 30 in an hour waits for the next pass.
- Runs stop when the account's usage is spent.

## Sessions

| Routine | Trigger | Model | Does |
|---|---|---|---|
| orchestrator | GitHub events (below), and hourly cron | Haiku | the cycle below; never writes code and makes no judgment calls: it runs `travel-cycle.sh` and stops |
| worker-implement | issue labelled `cloud-dispatch` | Opus | swaps the label for `cloud-dispatched`, then follows the repository's `.claude/briefs/implement.md`; has the App broker run a post-merge workflow it touches on its branch (`app-broker.sh dispatch`, #659) |
| worker-repair | PR labelled `cloud-repair` | Opus | `.claude/briefs/repair.md`; removes the label when it ends |
| worker-review | PR labelled `cloud-review` | Sonnet, and never the model that wrote the PR | reviews the labelled head; records the verdict (below); removes the label |
| worker-triage | issue labelled `cloud-triage` | Sonnet | on the `main-red` issue: reads the red default-branch runs it names; has the App broker re-run a flake once (`app-broker.sh rerun`), marks a clear small fix `cloud-ready`, or leaves it for the owner; comments the diagnosis. On the `route-request` issue: routes the listed batch (below, "Routing while traveling"). Removes the label |

### Events, not a short schedule

A routine's schedule cannot be shorter than an hour (the API answers `cron interval too short`),
so the orchestrator also has four GitHub event triggers (`routines.sh hook --role orchestrator`):

- `pull_request.labeled` with `cloud-tick`. A routine has no trigger for CI finishing, so each
  repository carries `.github/workflows/ci-tick.yml` (`routines.sh ci-tick`): when a run of one of
  its pull-request workflows completes, it removes and re-adds `cloud-tick` on that PR. A pass
  starts minutes after CI turns a PR READY or red.
- `pull_request.closed` when merged: main moved.
- `issues.labeled` on an issue carrying `cloud-ready`: new work to dispatch.
- `pull_request_review.submitted`: new threads.

Any pass may start at any time: one that finds the lease held ends `skipped=lease-held`, and the
hourly run catches what an event missed. A label filter matches the issue's or PR's labels, not
only the one just added, so a later label on a ticked PR also starts a pass; with Haiku a pass
that finds nothing to do costs little. The 30-fires-an-hour cap per routine bounds a burst.

Every routine:

- is created with `clear_mcp_connections: true`;
- has the target repository as a source;
- has tinkworks/waaagh as a source, and the orchestrator also has the state store;
- runs `$SCRIPTS` from a detached worktree of waaagh's `main`, made at the start of the run, never
  from the checkout: a run that a PR event starts in waaagh can find that PR's branch checked out.

No routine holds a GitHub App credential. A routine acts as the App only by asking the App broker
(below) to act.

Cloud sessions refuse GraphQL, so every call goes over REST. The scripts fall back on their own
(`orch_gh_api`). Merging needs a REST path too (`PUT /repos/{r}/pulls/{n}/merge` with `sha`; `pr-merge.sh` has
none yet, #266). From the cloud, the App broker makes that call.
Threads cannot be resolved from the cloud (`thread-resolution.md`). A PR blocked only on
unresolved threads waits for the host.

## State store contract

The store is a **new private git repository** used only for orchestration state, for example
`kaeawc/orchestrate-state` (#263). It is private because a public target repository must not
carry the decision queue and owner quotes. It uses plain git, with no database and no service.
Its root is a state root:

- set `ORCHESTRATE_STATE_DIR` to the checkout;
- there is **one folder per target repository**, `<owner>__<repo>/`, which is that repository's
  state directory, so `reviews.tsv`, `cloud-sessions.tsv`, `holds` and `decisions.md` live there
  unchanged;
- files of a repository-specific loop that predates these scripts may sit in a subdirectory of
  that folder.

Each repository's folder adds three files, so each target repository has its own lease:

| File | Format | Rule |
|---|---|---|
| `MODE` | `local` or `traveling` | The orchestrator acts only on `traveling`. Only the host's toggle writes it. |
| `LEASE` | `holder=<host\|none\|cloud-run:<id>> expires=<epoch> since=<iso>` | One writer. Details below. |
| `journal.tsv` | `iso<TAB>actor<TAB>action<TAB>detail` | Append-only. Every merge, label, verdict and lease change gets a row. |

How the lease works:

- A run takes it when the holder is `none` or the lease has expired. It commits that change and
  pushes it, and the push must fast-forward.
- Every repository's runs push to the same branch, so a rejected push is usually another
  repository's. `travel-store.sh` then takes the new history and redoes its command from the start,
  a few times with a random wait between. If another run took this repository's lease meanwhile,
  that is `skipped=lease-held`. If the retries run out, or the push fails for another reason, the
  pass stops without acting (`skipped=store-unwritable`).
- A pass commits its journal rows locally and pushes them with the release. If another repository
  pushed meanwhile, those unpushed commits are rebased first; pushed history never changes.
- The summary line ends in `store=…` when a write was lost, such as `store=lease-not-released`.
- A run renews the lease before any step that might outlast it, and releases it (`holder=none`)
  as its last push.
- The expiry is longer than one run (90 minutes for an hourly routine), so a crashed run frees
  the lease by the next hour but one.
- Never force-push the store, and never delete its history.

GitHub stays the source of truth for every fact it can hold. The store caches those facts and
keeps only what GitHub cannot:

- dispatched: the `cloud-dispatch` or `cloud-dispatched` label;
- repair in flight: the `cloud-repair` label;
- review verdict: a commit status;
- held: a label or the holds file;
- the ledgers' history, pacing and owner decisions: the store only.

No credential is ever written to the store or to a prompt. A prompt carries issue and PR numbers
and paths, nothing else. The host's toggle refuses to push anything that looks like a token.

## Review verdicts at the exact head

The rule from `roles/review.md` and `review-ledger.sh` still applies: the latest verdict must be
`ship`, recorded at the head being merged.

- **The verdict.** worker-review has the App broker post the commit status `orchestrate/review`
  on the head SHA it read:
  - `success` means ship;
  - `failure` means fix-first or rethink;
  - the description is `<verdict> <head9>: <one line>`;
  - the findings go in one PR comment.
- **Who posts it.** The status is posted as the dedicated GitHub App (#265), through the App
  broker. worker-review never posts it with its own identity. A status on the head whose creator
  is not the App counts as no verdict.
- **Why a status.** A status belongs to its SHA, so a push leaves the new head without a verdict
  and the PR holds. A PR approval from the session cannot carry the verdict. The author and the
  session's reviewer are usually the same GitHub user, and GitHub refuses an author's own approval.
  The App is a distinct identity, so its status can satisfy branch protection.
- **The ledger.** The orchestrator mirrors each status into `reviews.tsv`
  (`review-ledger.sh record --head`), so the other merge paths see the same verdict.
- **Update-branch merges.** The orchestrator may carry a status forward from a reviewed SHA to a
  head whose only later commits are GitHub update-branch merges (`orch_review_covers`). It posts
  the same status on the new head, through the broker, with `carried from <sha9>`.
- **Required status, while traveling.** The "waaagh travel guard" ruleset makes `orchestrate/review`
  a required status on the default branch, with the App (by App ID) as its only accepted source, so
  GitHub enforces the rule even against a bug in the orchestrator (#268). It is on only for a trip
  (`travel-guard.sh on` in the toggle's enter, `off` in its exit): at home, local merges do not post
  the status.

A PR merges only when all of these hold:

- `pr-ready.sh` says READY, with the campaign's advisory-check list; the pass judges the owner's
  PRs and Dependabot's (`--author <owner> --author app/dependabot`), by the same rule, with no
  shortcut for either;
- `orchestrate/review` is `success` at the head, or carried as above, and newer than any thread
  answer the PR's readiness counts (step 6);
- the latest ledger verdict is `ship`, and no repair is in flight;
- the PR is not held;
- the pass is still under the merge cap.

Main's state is not part of the rule: a red or unknown main never holds a merge
(`forward-fix.md`); the `main-red` issue is the one fix lane's claim.

The merge goes in by the head SHA, through REST.

**Who merges.** The dedicated GitHub App merges (#265), never the session's own identity.
Pushes made with Actions' `GITHUB_TOKEN` start no workflows, so a merge made with that token would
skip the default branch's post-merge CI. A merge made with an App installation token does start them.
Check this on one PR before the first trip.

## The App identity and its key

The owner creates the GitHub App, installs it on the target repositories, and holds its private
key. Automation never creates the App, never creates, reads, rotates or stores the
key, and never asks for it. A cloud session never sees the key or an installation token.

**How a cloud session acts as the App: the App broker** (owner decision, 2026-11-20, #268). The App
is `tinkworks-bot` (App ID 6221913, owned by the tinkworks organization and installed on all its
repositories, since 2026-12-14) on a tinkworks repository, and `waaagh-bot` (the owner's private
App) on any other target repository; the store does not need it. The scripts know it by its login
(`tinkworks-bot[bot]` or `waaagh-bot[bot]`, chosen by the repository's owner in `_lib.sh`'s
`orch_app_login_into`; `ORCHESTRATE_APP_LOGIN` overrides it).

- **Where.** One `app-broker.yml` workflow in each target repository, printed by
  `app-broker.sh workflow` from `skills/orchestrate/templates/app-broker.yml`. Its one step is the
  `tinkworks/waaagh/actions/app-broker` composite action, pinned to a waaagh commit, which holds all
  the checks below. waaagh's own copy runs the action from its checkout. There is no central
  broker. The pin reads `@<sha> # vX.Y.Z`, the newest waaagh release tag. The Release tag
  workflow cuts the next tag when the action changes on main (`dev/release-tag.sh`, #359), and each
  repository's Dependabot (github-actions) opens the PR that bumps its pin. It starts on a
  `repository_dispatch` event of type `app-broker`, which needs only Contents write: a cloud
  session's Claude GitHub App has that, but only Actions read, so GitHub refuses its
  `workflow_dispatch` (#268). `workflow_dispatch` stays for a manual run.
- **The key.** The `GH_APP_ID` and `GH_APP_PRIVATE_KEY` Actions secrets: on tinkworks, organization
  secrets visible to all its repositories (no repository keeps its own copy); elsewhere, the
  owner's repository secrets. No other copy exists.
- **The token.** One step mints an installation token with `actions/create-github-app-token`,
  scoped to that repository and to the permissions the write needs (`statuses`; `contents` and
  `pull-requests` for `merge`, plus `workflows` only when the PR changes a file in
  `.github/workflows`; or `actions` for `rerun` and `dispatch`). It lives only inside that job. It is never printed, passed as an output,
  written to the store, or returned to the caller. Reads use the run's read-only `GITHUB_TOKEN`.
- **Inputs.** `op` (`status`, `merge`, `rerun` or `dispatch`); `pr` and `sha`, plus `state` and `description`
  for `status` and `method` for `merge`; `run` and `full` (`true` re-runs every job, not only the
  failed ones) for `rerun`; `workflow` (a file name in `.github/workflows`) and `ref` for
  `dispatch`; in the event's `client_payload`. They reach the shell only
  through `env:`, and the workflow validates each one, since GitHub does not validate a payload.
- **Checks before acting:**
  - the caller is in the repository variable `APP_BROKER_ACTORS` (default: the owner);
  - the PR is open, not from a fork, and its head is still `sha`;
  - for `merge`, the newest `orchestrate/review` at `sha` is `success` and was posted by the App;
  - for `rerun` (#648), the run is completed, concluded `failure`, `cancelled` or `timed_out`, is
    on its first attempt (a run is re-run once: a second failure is a real red), and is not from a
    fork;
  - for `dispatch` (#659), `ref` is `main` or a `work/*` branch of this repository, `workflow` is
    not the broker itself, and the file at `ref` declares `workflow_dispatch`.
- **The call.** The broker then calls `POST /repos/{repo}/statuses/{sha}`,
  `PUT /repos/{repo}/pulls/{pr}/merge` with `sha`, or
  `POST /repos/{repo}/actions/runs/{run}/rerun-failed-jobs` (`/rerun` with `full`), or
  `POST /repos/{repo}/actions/workflows/{workflow}/dispatches` with `ref`. The Claude
  GitHub App a cloud session uses has no Actions write, so a session's own re-run or
  `gh workflow run` is a 403
  ("Resource not accessible by integration", kaeawc/spectra#1272); the App needs Actions write.
- **The caller.** A cloud session runs `"$SCRIPTS/app-broker.sh" status|merge --repo R --pr N --sha S`,
  `"$SCRIPTS/app-broker.sh" rerun --repo R --run ID [--full]` or
  `"$SCRIPTS/app-broker.sh" dispatch --repo R --workflow FILE --ref BRANCH`, which sends that
  event. It confirms the result on its next pass (`app-broker.sh check --sha S`, a read of the PR,
  the run's `run_attempt`, or `app-broker.sh result --workflow FILE --ref BRANCH`: a run whose
  head is BRANCH's head) and never assumes success from the dispatch.

**Verified 2026-11-21.** waaagh-bot has Commit statuses write. The broker is on the default branch
of waaagh, spectra and krit, and in an open auto-mobile PR. A cloud session ran
`app-broker.sh status` and the run posted `orchestrate/review` as `waaagh-bot[bot]` (run
44891130437, actor `kaeawc`). The owner declined to give the Claude GitHub App Actions write: its
pending permission request would also add Webhooks write and Repository creation write on every
repository.

**Verified end to end 2026-11-23 (#360).** In waaagh (the local action), on PR #368:
- `status` posted `orchestrate/review` = success as `waaagh-bot[bot]` (run 45164491110), and
  `check` read it back.
- These requests were refused, and each wrote nothing:
  - `merge` with no App status: "is not success: absent" (run 45164358898);
  - a SHA that is not the PR's head (run 45164473447);
  - a caller outside `APP_BROKER_ACTORS`, waaagh-bot[bot] itself (run 45164642636).
- `merge` merged the PR that wrote this line at its reviewed head; the run ID is on #360. (#368
  and #378 were merged by hand before the broker ran.) A `merge` sent after a hand merge is
  refused with "PR is not open" and writes nothing (run 45182264941).

In spectra (the action pinned `@805b65b # v0.1.0`), on throwaway PR spectra#703:
- `status` posted success as `waaagh-bot[bot]` (run 45164855639).
- A wrong SHA was refused (run 45164833898).

Dispatches for one PR share a concurrency group. GitHub keeps only one pending run per group, so
when three dispatches for the same PR arrive while the first is still running, the middle one is
cancelled before it starts (spectra run 45164836449). The caller already confirms every request
on its next pass (`check`, or a read of the PR): on `absent`, send it again.

## The cycle (each pass)

1. **Lease.** Exit unless `MODE=traveling` and the lease can be taken.
2. **Main health.** Run `main-health.sh` and report it (`main=<state>`); it holds no merge. On red,
   file one `main-red` issue naming the red runs, labelled `cloud-triage` (worker-triage diagnoses
   it), or comment on the open one and re-add the label, once per set of red runs (journal
   `main-red`).
3. **Settle.** Run `review-ledger.sh settle` and mirror new statuses into the ledger. A worker
   label older than 3 hours with no PR activity is a stalled run: remove the label, journal it,
   and route the issue again next hour, once. `cloud-dispatched` (worker-implement's swap for
   `cloud-dispatch`) is settled by the issue's `work/<N>-auto` PR: while it is open the label
   stays; once one merged after the issue's latest dispatch (the journal's `label` row, else the
   label's timeline event) the label is removed and journaled (`label-cleared`), so a "Part of
   #N" PR that leaves the issue open makes it a dispatch candidate again, `cloud-ready` kept. A
   merge from before that dispatch is the previous round's and clears nothing: the new worker may
   still be running. With no open PR on the branch and none whose body names `#N`, the label goes
   once the issue is idle 3 hours.
4. **Merge.** Ask the App broker to merge each PR that meets the rule above. Journal each request,
   and journal the merge once the next read confirms it.
5. **Review.** Add `cloud-review` to READY PRs that have no verdict at their head, with a cap per
   pass.
6. **Repair.** Add `cloud-repair` to PRs with a failing required check or a conflict, at most once
   an hour per PR and at most 2 per stack. A fix-first verdict (the App's `orchestrate/review` is
   `failure` at the head) counts too, even with every check green: once per head (#647). So do,
   once per head:
   - a PR review-flagged (`pr-ready.sh` SKIP `review:stale` or `review:fix-first`) or held
     until review-ship by a repair (SKIP `hold`), that would be BLOCK with a failing check or a
     conflict without that exclusion (`pr-ready.sh --judged`, column 7). Without this, its hold
     or stale verdict hides the failure, and a review never sees it READY. The verdicts
     `rethink` and `fixing`, the `hold` label and any hold the owner set are never repaired;
   - a PR whose only blocker is unresolved review threads (`threads=<n>`), with no review-ship
     hold: the repair worker answers each thread with a change or a reason, and does not resolve
     it. Readiness here counts a thread started by someone else (a reviewer, a bot) whose last
     comment is a reply from the PR's author as answered (`pr-ready.sh --answered-threads`); a
     thread the author's account started never counts, whoever replies. The PR goes READY and to
     worker-review, which judges each answer: an inadequate one is fix-first. Such a PR merges
     only on an App `orchestrate/review` success newer than the newest answer (pr-ready.sh's
     `answered:<time>`, column 7); an older verdict, say from before a reply that pushed nothing,
     sends it to review again, and a newer failure is a fix-first like any other, with its own
     repair at that head. No threads
     repair starts while `cloud-review` is on the PR, and the reviewer reads the threads again
     just before it posts, so a status newer than an answer has judged that answer.

   A PR with a repair in flight (`review-ledger.sh inflight`) gets no second one. A Dependabot
   PR is never pushed to: on a conflict the pass comments `@dependabot rebase`, once per head; a
   failing check waits for the host.
7. **Dispatch.** Add `cloud-dispatch` to `cloud-ready` issues that have no PR, branch, ledger row
   or open blocker (`open-blockers.sh`: native links, body lines, and "Blocked by #N" in comments
   by the owner or the App), up to the campaign's busy-worker target.
   **Route.** When too few dispatchable `cloud-ready` issues are left, ask worker-triage to route
   a batch of unrouted ones (below).
8. **Hygiene.** Strip attribution lines from PR bodies the workers opened.
9. **Write back.** Push the state and release the lease.

## Routing while traveling

Locally the router (`roles/router.md`, `routing.md`) gives every issue its route. While the host is
off nothing else does, so once the `cloud-ready` queue drains dispatch would stop, however large the
unrouted backlog (#672). The orchestrator notices; worker-triage, where judgment is allowed, routes:

- **Need.** After dispatch, `travel-cycle.sh` counts the `cloud-ready` issues still dispatchable: no
  worker label, no open PR closing them, not found blocked (candidates past the busy target are
  not checked for blockers and count). Fewer than `--route-low` (default twice `--busy`, so 20) is
  a need.
- **Request.** It lists the oldest unrouted open issues, at most `--route-cap` (10): no route label
  (`cloud-ready`, `needs-local:*`, `hive-ready`), no skip label (`issue-route.sh`'s defaults), not
  excluded by the owner, not `main-red`, not claimed (assigned, a worker label, `hold`, or named by
  an open PR), and opened by the owner, the App or `github-actions[bot]`: a stranger's issue on a
  public repository waits for the host. An issue in a request of the last `--route-again-hours`
  (72) is left out too, so issues triage leaves unrouted cannot fill every batch. One open `route-request` issue carries the batch: filed
  with `cloud-triage` the first time, then a comment with the next batch and `cloud-triage` again.
  No new request within `--route-hours` (6) of the last (journal `route-request`). If
  `cloud-triage` is still on it after that, the run failed: the pass takes the label off and adds
  it again, with the failed batch after any issue not asked for yet. A request GitHub refused is not journaled, so the next pass tries
  again. Nothing unrouted: no request.
- **Routing.** worker-triage routes each listed issue with `issue-route.sh set` by the router's
  rules: `cloud-ready` for code-only work, `needs-local:<type>` with the local-work comment
  otherwise; done or needs-decision issues stay unrouted. It comments the outcome on the request
  issue and removes `cloud-triage`. A new `cloud-ready` label starts an orchestrator pass.
- **The owner's exclusion.** An issue labelled `route:parked`, or carrying any label listed in the
  state directory's `route-exclude` file (one label per line, `#` comments; in the store,
  `<owner>__<repo>/route-exclude`), is never routed: the request leaves it out, worker-triage
  skips it, and `issue-route.sh` (status and `set`) treats it as skipped. worker-triage's session
  has no store, so there `issue-route.sh` knows only `route:parked` and the request's text carries
  the file's labels. Label case does not matter. Park a p3
  backlog with one line, `p3`.

Pace every call with `gh-budget.sh`, using the cloud identity's own quota. On exit 75, skip the
step and do not loop.

## Paused while traveling

These wait for the host and are not rerouted to the cloud:

- `needs-local:*` lanes. The router still labels issues for them.
- Device rechecks, and the PRs they hold.
- Self-hosted runners on the host. Turn off the repository variable that routes CI to them.
- Manual-test rounds and the verification cadence.
- Releases. They are cut on the host from a verified-green SHA (`forward-fix.md`, "Releases");
  merging is never frozen for them.
- Resolving review threads. A PR whose only blocker they are gets `cloud-repair` (step 6) to
  answer them, and an answered thread no longer holds it.
- Kotlin and Gradle repairs that the campaign routes to the host.

Owner questions are queued in `decisions.md` and never block. The stated defaults apply
(`owner-decisions.md`).

## Toggle on the host

One command enters and leaves traveling mode. It does a dry run by default, and it never
force-pushes.

- **enter**, in order:
  1. Refuse while the host's merge loop heartbeat is fresh or a device lock is held.
  2. Scan the state for secrets.
  3. Copy the state into the store and set `MODE=traveling` and `LEASE holder=none`.
  4. Push.
  5. Turn off the self-hosted-runner variable.
  6. Turn the travel guard on in each target repository (`travel-guard.sh on --app-id <App ID>`:
     6221913, tinkworks-bot, on a tinkworks repository).
  7. Write a local `TRAVELING` marker.
  8. The owner then enables the routines.
- **exit**, in order:
  1. The owner disables the routines first.
  2. Refuse while a cloud run holds an unexpired lease.
  3. Write `LEASE holder=host` and `MODE=local`, and push.
  4. Back up the local copies and copy the store's state back.
  5. Turn the travel guard off in each target repository (`travel-guard.sh off`).
  6. Turn the variable on and remove the marker.
  7. Restart the host loops.
- **status** prints the marker, the heartbeat age, held locks, the store's `MODE` and `LEASE`, and
  the variable.

## Failure modes

| Failure | Guard |
|---|---|
| Two writers (the host and the cloud, or two runs) | The lease, fast-forward-only pushes, and exit refusing an unexpired cloud lease |
| A stray event starts a worker | The worker checks its label first and exits |
| A worker hangs and still shows as running | The label-age sweep in step 3; route again once |
| Duplicate dispatch | The orchestrator checks the label, ledger, PR and branch; the worker checks the PR and branch again |
| A stale verdict | The status is bound to its SHA, and merging reads the status at the head |
| A forged verdict | Only a status posted by the App counts. The broker checks the head and the App's status again before it merges |
| The App key leaks | The key stays in each repository's Actions secret. No session, prompt or store file ever holds the key or a token |
| Main red | One `main-red` issue, one fix lane (worker-triage, then a `cloud-ready` fix); merges go on (`forward-fix.md`) |
| The `cloud-ready` queue drains | The route step: one `route-request` issue, a capped batch for worker-triage, the owner's exclusion honoured |
| A blocker stated only in a comment | `open-blockers.sh` reads "Blocked by #N" in comments by the owner or the App (`tinkworks-bot[bot]` on tinkworks, else `waaagh-bot[bot]`; #672) |
| Quota spent | `gh-budget.sh` reserves; skip the step |
| A secret in state or a prompt | The toggle's scan; prompts carry numbers only |
| Attribution lines or the skip-CI phrase from a worker | The briefs forbid both. The orchestrator strips attribution, and gives a skip-CI head one empty commit with a normal message |
| Usage spent | Runs stop. The state stays consistent, because every step is journalled and the lease expires |

## Decisions and rejected options

| Question | Decision | Rejected |
|---|---|---|
| State store (#263) | A new private repository, one folder per target repository, plain git with a lease file and fast-forward-only pushes | A branch of the target repository, because a public repository would expose the decision queue |
| How a label starts a worker (#264) | Each worker routine's GitHub event trigger on label events, with the label self-check, and the 30-fires-per-hour cap accepted | An Actions workflow that calls the routine's `/fire` endpoint, because it needs a routine token stored as a secret |
| Merge and verdict identity (#265) | A dedicated GitHub App, created by the owner, who holds its key | The cloud session's own identity, because it is the PR author and cannot satisfy branch protection. Actions' `GITHUB_TOKEN`, because its merges start no workflows |
| How a session acts as the App (#268) | An App broker workflow in each target repository, using that repository's App secrets; the verdict is a commit status; GitHub requires it from the App only while traveling (travel guard) | A central broker in the store, because it needs one more copy of the key. Handing a session the key or a token, because automation never handles the key. A component on the owner's host, because the host is off while traveling. A ruleset that is always on, because local merges at home do not post the status |
