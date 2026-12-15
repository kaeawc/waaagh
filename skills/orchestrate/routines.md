# Traveling-mode routines: create, refine, tear down

Traveling mode (`traveling-mode.md`) runs a repository's delivery loop from Claude Code cloud
routines while the owner's host is off. Each repository has five routines, and a `ci-tick.yml` workflow that starts the orchestrator when CI finishes:

| Role | Trigger | Model | Sources | What it does |
|---|---|---|---|---|
| orchestrator | hourly, `M * * * *`, and GitHub events: `cloud-tick` on a PR (ci-tick.yml), a merge, an issue with `cloud-ready`, a review | Haiku | the repo, the state store, waaagh | one `travel-cycle.sh run` pass: lease, main health (files the `main-red` issue), settle, merge through the App broker, label work for the workers, journal |
| worker-implement | GitHub `issues` events | Opus | the repo, waaagh | an issue labelled `cloud-dispatch`: implement it per `.claude/briefs/implement.md`; have the App broker run a post-merge workflow it touches on its branch (`app-broker.sh dispatch`, #659) |
| worker-repair | `pull_request` events, label `cloud-repair` | Opus | the repo, waaagh | repair the PR per `.claude/briefs/repair.md`; same post-merge workflow run through the broker |
| worker-review | `pull_request` events, label `cloud-review` | Sonnet | the repo, waaagh | review the head SHA, then have the App broker post `orchestrate/review` |
| worker-triage | `issues` events, label `cloud-triage` | Sonnet | the repo, waaagh | diagnose the red runs the `main-red` issue names: have the App broker re-run a flake once (`app-broker.sh rerun`, #648), mark a clear fix `cloud-ready`, or leave it for the owner |

The orchestrator's event triggers come from `routines.sh hook --role orchestrator`, which prints
four bodies, one per line: send each with `RemoteTrigger create_webhook_trigger`. The ci-tick
workflow comes from `routines.sh ci-tick --dir <checkout>` and goes in by PR, like the broker
workflow; regenerate it when a pull-request workflow is added or renamed.

Each prompt lives in `templates/routines/<role>.txt`, which is the only copy. `{{REPO}}`, `{{STORE}}`
and `{{WAAAGH}}` are filled in by `scripts/routines.sh render`. `roles/cloud-orchestrator.md`
explains the rules the prompts follow.

Three skills in this plugin run the procedures below:

- `travel-routines-create`
- `travel-routines-refine`
- `travel-routines-teardown`

## Ground rules

- **Routines stay disabled while the owner is home.**
  - Creating one never enables it.
  - Enabling happens only after `travel.sh enter --apply`.
  - Disabling happens before `travel.sh exit --apply`.
- **No routine holds a key or a token.** A routine acts as the GitHub App only through the App
  broker workflow in its repository (`templates/app-broker.yml` and `actions/app-broker`).
- **Every routine is recorded.**
  - `routines.sh record` writes it to `routines.tsv` in the repository's state dir
    (`~/.claude/orchestrate/<owner>__<repo>/`).
  - A teardown deletes what is recorded there, plus anything listed under a `travel: ` name.
- **The session sends the bodies.** `routines.sh` only prints them. The session sends each body
  with the RemoteTrigger tool and records the ID it gets back.

## What the RemoteTrigger API can and cannot do

Checked on 2026-11-21.

| Need | How |
|---|---|
| Create | `RemoteTrigger create` with `routines.sh render`'s body. The response's `trigger.id` (`trig_…`) is the routine |
| Wire a worker to GitHub | `RemoteTrigger create_webhook_trigger` with `routines.sh hook`'s body, as the API documented it on 2026-12-09 (#599): `{routine_trigger_id, hook_type: "app", source: "github", scope_id: "github.com/owner/repo", events: [...], filter: {clauses: [{field, op: "FILTER_OP_IN", values: [...]}]}}`. `implement`: `events: ["issues.labeled"]`, field `issue.labels`, values `["cloud-dispatch"]`. `repair` and `review`: `events: ["pull_request.labeled"]`, field `pr.labels`, values `["cloud-repair"]` or `["cloud-review"]`. Other event names may be saved and never fire, and unknown keys, inside `filter` too, are dropped. The 2026-12-09 creates echoed every field back, filter included, with `warnings: []`. Whether `pr.labels` matches the PR's labels at event time is still to be measured ([Check the label filter](#check-the-label-filter-361)); every worker prompt checks its own label first and exits on any other event. `repair` does not list `pull_request.labeled.draft`: nothing shows a repair is labelled while its PR is a draft (the orchestrator labels, then holds the PR as draft while the repair runs) |
| Change a prompt, model, sources or schedule | `RemoteTrigger update` with `routines.sh render --update`'s body, a partial update that never touches `name` or `enabled` |
| Enable or disable | `RemoteTrigger update` with `{"enabled": true}` or `{"enabled": false}` |
| Delete | **Not in the tool.** The claude.ai page deletes a routine with `DELETE /v1/code/triggers/<id>`: open `https://claude.ai/code/routines/<id>`, open the menu beside the routine's name, choose **Delete**, then confirm. This deletes its webhook triggers and run history too. A session can do this in a browser where the owner is signed in to claude.ai (Claude in Chrome), or the owner does it |
| Check the result | `RemoteTrigger list` (no routine named `travel: … (<repo>)` remains), `get <id>` (404 once it is deleted), `list_runs` and `get_run_log` to debug a run |

## Create

Prerequisites, per target repository. Check each one, and fix any that is missing first.

1. **The GitHub App** is installed on the repository: `tinkworks-bot` (App ID 6221913, org-owned)
   on a tinkworks repository, `waaagh-bot` (on the owner's personal account) elsewhere. It has these
   permissions:
   - Contents: write
   - Pull requests: write
   - Commit statuses: write
   - Actions: write (the broker's `rerun`, which worker-triage uses to re-run a flake, #648, and
     its `dispatch`, which worker-implement and worker-repair use to run a post-merge workflow on
     their branch, #659)
   - Workflows: write (the broker's `merge` of a PR that changes a file in `.github/workflows`;
     without it those PRs fail to merge and the owner merges them, and every other PR still merges)

   The repository can read the Actions secrets `GH_APP_ID` and `GH_APP_PRIVATE_KEY`: on tinkworks
   they are organization secrets visible to every repository, and no repository keeps its own copy;
   elsewhere they are repository secrets. The scripts count statuses and comments from the App's
   login: `tinkworks-bot[bot]` on a tinkworks repository, else `waaagh-bot[bot]`;
   `ORCHESTRATE_APP_LOGIN` (or travel-cycle.sh's `--app`) overrides it.
2. **The App broker workflow.** Commit the output of `scripts/app-broker.sh workflow` as
   `.github/workflows/app-broker.yml`, through a PR, on the default branch. It pins
   `tinkworks/waaagh/actions/app-broker` to the commit of waaagh's newest release tag
   (`@<sha> # vX.Y.Z`). Give the repository a Dependabot `github-actions` entry, so each new
   waaagh release reaches it as a bump PR (#359). If the repository limits which Actions may
   run, allow `tinkworks/waaagh/actions/app-broker@*`. Optionally, the repository variable
   `APP_BROKER_ACTORS` lists who may start the broker; it defaults to the owner.
3. **The briefs.** Install them with `scripts/cloud-dispatch.sh briefs install --gates "<the repo's
   gate commands>"`, then commit `.claude/briefs/implement.md` and `repair.md` through a PR.
4. **The labels.** Run `scripts/routines.sh labels --repo R --apply`.
5. **The state store.**
   - A private repository, `<owner>/orchestrate-state` by default.
   - Every routine's GitHub access must reach it.
   - Check its folder with `travel-store.sh mode --store <checkout> --repo R`.
6. **A cloud environment** (`env_…`).
   - Look at `RemoteTrigger list`: an existing routine's `job_config.ccr.environment_id` shows which
     environment it uses.
   - The routines need network access to GitHub and the toolchain the briefs' gates run.
   - If no environment fits, the owner creates one on claude.ai and gives you its ID.

Then, for each repository:

```
routines.sh render --role orchestrator --repo R --env ENV --minute M   # pick a minute per repo, e.g. 7 and 37
  → RemoteTrigger create (body) → id → routines.sh record --role orchestrator --repo R --trigger-id ID
for role in implement repair review:
  routines.sh render --role $role --repo R --env ENV
    → RemoteTrigger create → id → routines.sh record --role $role --repo R --trigger-id ID
  routines.sh hook --role $role --repo R --trigger-id ID → RemoteTrigger create_webhook_trigger
```

Leave all of them disabled. Finish by running a dry pass against a throwaway store set to
traveling. The live repository is read, and nothing is written:

```
git init -q -b main /tmp/drystore && git -C /tmp/drystore commit -q --allow-empty -m init
mkdir -p /tmp/drystore/<owner>__<repo> && echo traveling >/tmp/drystore/<owner>__<repo>/MODE
git -C /tmp/drystore add -A && git -C /tmp/drystore commit -qm mode
scripts/travel-cycle.sh run --repo R --store /tmp/drystore --holder dry-run --dry-run
```

To go traveling, run `travel.sh enter --repo R... --store <store checkout> --app-id N
[--runner-var NAME] --apply`. Then send `RemoteTrigger update {"enabled": true}` to each recorded
routine.

## Refine

1. Edit `templates/routines/<role>.txt` (or the model, sources or schedule rules in `routines.sh`)
   through a waaagh PR, so every repository gets the change.
2. For each recorded routine of that role (`routines.sh list --repo R`):
   - render the update body: `routines.sh render --role ROLE --repo R --env ENV [--minute M]
     --update`;
   - send it with `RemoteTrigger update`;
   - read it back with `RemoteTrigger get`.
3. A trigger change (events, filter) cannot be updated in place. Tear that worker down and create
   it again.
4. To check a change, use `RemoteTrigger run <id>` on a disabled routine. For the orchestrator, do
   this only while the store says `MODE=local`, so the pass skips. Then read the run with
   `list_runs` and `get_run_log`.

## Tear down

1. If the store says `MODE=traveling`, disable the routines first. Then run `travel.sh exit ...
   --apply` to take the campaign back.
2. Disable every recorded routine with `RemoteTrigger update {"enabled": false}`. This takes effect
   at once, even if a deletion then stalls.
3. Delete each routine on claude.ai (the table above). Check each confirmation dialog: it names the
   routine it deletes.
4. Check with `RemoteTrigger list` that no `travel: … (R)` routine remains. Then run
   `routines.sh forget --repo R --trigger-id ID` for each one.
5. Optional: remove the labels, the briefs and the broker workflow from the repository, by PR for
   the files. Keep them if the repository may travel again.

## Check the label filter (#361)

The filter is now echoed back (#599), so it is known to be saved. What remains to measure: does
`pr.labels` match the PR's labels at event time, so that a later `labeled` event for another label
still fires the worker while ours is on? If it does, each such event costs a worker start that exits at its
label check, and counts toward the routine's hourly cap of GitHub events. The docs say the Labels
filter matches "Labels applied to the PR", the PR's labels at the time of the event, not only the
label just added
([Add a GitHub trigger](https://code.claude.com/docs/en/routines#add-a-github-trigger)). Step 7
measures that.

Run this from a Claude Code session on the owner's account, where `RemoteTrigger list` works. A
Hive worker session gets `Remote triggers unavailable: essential-traffic-only` (2026-11-25).
`SCRIPTS` is `skills/orchestrate/scripts`. Wait about a minute after each GitHub step, so the
events stay separate and each run can be matched to its step.

1. **A test repository** `T` (`owner/name`) that the Claude GitHub App is installed on, with
   webhook delivery on. A throwaway repository is best: the worker will review a PR there. It needs
   the labels (`"$SCRIPTS/routines.sh" labels --repo T --apply`) plus one other label, e.g.
   `gh label create other --repo T`. It needs no broker workflow, briefs or state store.
2. **Create one worker-review routine**, as `travel-routines-create` does, for this role only:
   - `"$SCRIPTS/routines.sh" render --role review --repo T --env ENV`, then send it with
     `RemoteTrigger create`. Note `trigger.id` as `ID`, then run
     `"$SCRIPTS/routines.sh" record --role review --repo T --trigger-id ID`.
   - `"$SCRIPTS/routines.sh" hook --role review --repo T --trigger-id ID`, then send it with
     `RemoteTrigger create_webhook_trigger`. This body, filter included, is what gets tested.
   - `RemoteTrigger update ID {"enabled": true}`. A disabled routine does not fire, so this check is
     the one place a routine is enabled outside a trip. Step 8 disables it.
3. **Open a PR without the label** (`opened`):

   ```
   gh repo clone T /tmp/lf && cd /tmp/lf && git switch -c lf-check
   date >lf.txt && git add lf.txt && git commit -m "label filter check"
   git push -u origin lf-check
   gh pr create --repo T --fill
   ```
4. **Push to it** (`synchronize`): `date >>lf.txt && git commit -am push && git push`.
5. **Add another label** (`labeled`, not ours): `gh pr edit lf-check --repo T --add-label other`.
6. **Add `cloud-review`** (`labeled`, ours):
   `gh pr edit lf-check --repo T --add-label cloud-review`. Wait until `RemoteTrigger list_runs ID`
   shows a run for it.
7. **Add another label while the PR carries `cloud-review`** (`labeled`, not ours, PR labelled):
   `gh pr view lf-check --repo T --json labels` must list `cloud-review`. If the review run
   removed it, add it again and wait for that run first. Then
   `gh pr edit lf-check --repo T --remove-label other` and
   `gh pr edit lf-check --repo T --add-label other`. This is the case #599 left open. Steps 3 and
   4 cannot fire the narrowed `pull_request.labeled` trigger; they stay as a control.
8. **Read the runs, then tear down.** `RemoteTrigger list_runs ID`, then `get_run_log` on each run:
   its prompt shows the event that fired it. Then `RemoteTrigger update ID {"enabled": false}`,
   delete the routine on claude.ai (`travel-routines-teardown`),
   `"$SCRIPTS/routines.sh" forget --repo T --trigger-id ID`, and close the PR.

`list_runs` lists only fires that created a session, which is exactly the cost in question. Read
which steps got a run:

| Step 5 | Step 6 (and any re-add) | Step 7 | Reading |
|---|---|---|---|
| none | one each | none | the filter applies to the label just added |
| none | one each | one | the filter applies to the PR's labels: another label added while ours is on fires the worker |
| one | one each | one | the filter is ignored: every `labeled` event fires the worker |
| none | none | none | nothing fired: check webhook delivery and that the routine is enabled |

Post which steps got a run, and each run's event, on #361. Then add a dated line under
[Record](#record), and update the "Wire a worker to GitHub" cell above.

The event is already narrowed to `pull_request.labeled`. If the filter is ignored, accept the cost:
a worker fires on every `labeled` event and exits at its label check.

If the filter applies to the PR's labels, a worker also fires when another label is added while its
own is on, e.g. the orchestrator adding `cloud-review` during a repair. Those runs exit at the
prompt's label check, but each one counts toward the hourly cap.

## Record

- **2026-11-21.** Created disabled, for kaeawc/auto-mobile (minute 7) and kaeawc/spectra
  (minute 37), in the environment `env_016tduca82jMQhAUAe2yekM9`. Every create body is
  reproduced byte for byte by `routines.sh render` (the uuid aside).
- **2026-11-21, later.** All eight routines were torn down through the claude.ai page as a teardown
  exercise. Each deletion was a `DELETE /v1/code/triggers/<id>` that returned 200, and
  `RemoteTrigger list` then showed no `travel:` routine.
- **2026-11-25.** The label filter check (#361) has not run. From a Hive worker session,
  `RemoteTrigger list` returned `Remote triggers unavailable: essential-traffic-only`, so no
  routine or webhook trigger could be created there. The owner runs
  [Check the label filter](#check-the-label-filter-361). Until its result is recorded here,
  treat the filter as unverified.
