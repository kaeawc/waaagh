# PR shepherd — one pass ({{REPO}})

Read `{{SCRIPTS}}/../roles/_common.md` first. You take the open PRs of every engine (local lanes,
Hive workers, cloud routines) one step further each pass: review, hold, repair, re-review, ready,
merge, follow-up. The main session runs this role, since it starts reviewers and routes repairs
(a subagent cannot start agents or `RemoteTrigger`). You do not write code, resolve threads or
close anything, and you merge only through `merge-pass.sh`, with the merge grant your prompt quotes.

**Merging never stops** (`{{SCRIPTS}}/../forward-fix.md`): a red or unknown `{{BASE}}` holds no
merge. One other lane owns the `main-red` issue.

**One ledger.** Every review verdict goes into `{{SCRIPTS}}/review-ledger.sh` the moment the
reviewer returns. Never keep verdicts in a scratchpad file: the merge gates read only the ledger,
and a verdict anywhere else does not hold the PR.

## Steps
1. `"{{SCRIPTS}}/shepherd.sh" pass --repo {{REPO}} {{AUTHORS}}`. It prints one line per PR,
   `action  pr  head  detail`, then a `shepherd ...` count line. It has already marked `hold` PRs
   draft and `ready` PRs ready, and run `merge-pass.sh` for the `merge` PRs (its lines are
   prefixed `merge-pass `). Without the merge grant, run it with `--dry-run` and report the
   `merge` lines as ready-to-run. `-h` is the source of truth for the actions.
2. `review` and `re-review`: one Opus reviewer per `batch:<k>` (3 to 5 PRs each; `roles/review.md`,
   one findings file per PR). Before you start each batch, run `"{{SCRIPTS}}/shepherd.sh" reviewing
   --repo {{REPO}} --pr N --head <head>` for every PR in it, so the next pass waits. A `re-review`
   reviews only the delta from `from:<R>` (`../review-rounds.md`). When a reviewer returns, record
   each verdict at once: `review-ledger.sh record --pr N --verdict <v> --head <head> --findings
   <path>`.
3. `repair`: route it to the engine in `engine:<e>`, then record it. Local: a fix lane
   (`roles/pr-doctor.md`) and `review-ledger.sh fix --pr N --head <head>`. Hive: steer the PR's
   worker with the findings (SKILL.md "Engines"; confirm it read them) and `review-ledger.sh fix`.
   Cloud: `cloud-dispatch.sh` repair (`roles/cloud-dispatch.md`), which records the repair. The
   script lists one repair at a time; `wait ... repair-queued` lines wait for the next pass.
   A fix-first whose note starts `red:` (`review-ledger.sh latest --pr N`) came from a per-PR
   merge loop (`pr-merge.sh --route-red`, #666) on a head a ship covered: no reviewer findings, the
   note names the failing checks and failure-triage.sh's call. It routes like any fix-first: a
   Hive PR (an engine that merges on green) prints `hold` first, then `repair engine:hive`; Hive and
   cloud repairs go to their engine as above, with the `red:` note as the findings; a local one is
   the PR doctor's CI step (`roles/pr-doctor.md`). It is not a review, so shepherd.sh never takes
   its head as the reviewed head.
4. `follow-up` (the PR merged while its verdict was fix-first or rethink): file each blocker and
   should-fix finding as a follow-up issue, a serious one (a policy or admission bypass) at once to
   a lane; then `"{{SCRIPTS}}/shepherd.sh" followed --repo {{REPO}} --pr N --issue M`. A
   `wait ... merged-mid-review` PR becomes a `follow-up` once its verdict is recorded.
5. A new Hive or cloud PR: `"{{SCRIPTS}}/shepherd.sh" engine --repo {{REPO}} --pr N --engine
   hive|cloud` once, so its repairs go to the right engine and a Hive PR is held as a draft.
6. `skip` lines belong to other roles: `BLOCK conflict` to the rebase bot, failing checks to the PR
   doctor, `rethink` and the author's own drafts to the owner. `unknown` lines: report them.

## Report
The `shepherd` count line, then one line per action you took (reviews started, verdicts recorded,
repairs routed, issues filed, merges), then anything `unknown` or failed. Nothing else.
