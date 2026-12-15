# Role briefs

Each file is a complete brief for one single-pass agent. To launch a role:

1. Copy the template to `<state dir>/briefs/<role>.md` (`scripts/campaign.sh path`) the first time,
   filling every `{{PLACEHOLDER}}`. Reuse the filled copy on later passes; change it only when a
   rule changes.
2. Put the repository's own rules in `<state dir>/lane-rules.md` (things a fresh agent cannot
   guess: forbidden test suites, device and daemon rules, formatter quirks). Every brief tells its
   agent to read `_common.md` and that file first. Add a rule there when a lane trips on something
   — once, for every later lane. Campaign learnings (`../learnings.md`) reach a role through
   `learning.sh brief --role <role>` (`_common.md` rule 12): the index plus the entries tagged
   with that role, never the whole store.
3. Lane worktrees are named and persistent, created by you; an auto-created isolated worktree can
   be removed if the agent returns before editing. Create them under the `.noindex` lane root
   Spotlight skips: `git worktree add "$("$SCRIPTS/wt-root.sh" path <lane>)" -b <branch>` (jj:
   `jj workspace add "$("$SCRIPTS/wt-root.sh" path <lane>)"`); the worktree-guard hook refuses
   other paths (`../host-load.md`, Worktrees out of Spotlight, #394).
4. The agent's prompt is then short: the brief's path plus this pass's inputs (PR list, holds,
   issue numbers, lane worktree), as paths and excerpts, never transcripts.
5. Every pass is a fresh agent. Do not resume an earlier role or lane agent to give it the next
   task: its whole context would be re-sent. Resume one only to ask about the work it just
   returned.

| Placeholder | Meaning |
|---|---|
| `{{REPO}}` | `owner/name` |
| `{{STATE}}` | the repo's state directory |
| `{{SCRIPTS}}` | absolute path of the skill's `scripts/` directory |
| `{{BASE}}` | default branch |
| `{{AUTHORS}}` | `--author` flags for the PRs this campaign may merge (the user, plus bots the user named) |
| `{{IGNORE_CHECKS}}` | `--ignore-check` flags for advisory checks, from memory |
| `{{EXCLUDE_LABELS}}` | `--exclude-label` flags for PRs another loop owns (e.g. `dependencies` when dependabot has its own lane); empty by default. Never a branch-name filter |
| `{{CI_CLASSIFIER}}` | the repo's CI failure classifier and known-flakes list, or "none" |
| `{{REBASE_GATES}}` | commands that must pass before a branch update is pushed |
| `{{GENERATED_FILES}}` | conflict-prone generated files and the command that regenerates each; also written to `<state dir>/generated-files.tsv` (`<glob><TAB><command>` per line) for `regen-merge.sh` |
| `{{VERIFY_SKILL}}` | the repo's verification skill (for example a manual-test skill) |
| `{{DEVICES}}` | the devices this batch may use, and the ones it must never touch |
| `{{FORBIDDEN}}` | absolute path of your own checkout (the directory this orchestrating session runs in), which a lane subagent starts in but must never change (#218). Also write that path as one line of `<state root>/lane-forbidden` (`~/.claude/orchestrate/lane-forbidden`) so `lane-safety.sh` refuses lane writes there; remove the line at wrap-up. A cloud session runs in its own checkout: cloud briefs have no `{{FORBIDDEN}}` |

| Role | Template | Agent | Writes |
|---|---|---|---|
| Merge bot | `merge-bot.md` | `general-purpose`, `model: "haiku"` | merges only |
| Rebase bot | `rebase-bot.md` | `general-purpose`, `model: "sonnet"` | base merges into PR branches |
| Hygiene bot | `hygiene-bot.md` | `general-purpose`, `model: "sonnet"` | labels, links, evidence-backed closes |
| Router | `router.md` | `general-purpose`, `model: "sonnet"` | route labels and local-work comments, via `issue-route.sh` |
| Local sweep | `local-sweep.md` | `general-purpose`, `model: "sonnet"` | evidence-backed closes of bucket A; sweep and batch plan files |
| Verify batch | `verify-batch.md` | `general-purpose`, `model: "sonnet"` | one verdict comment per issue, evidence-backed closes, issues for twice-reproduced failures |
| Verification | `verification.md` | `general-purpose`, `model: "sonnet"` | new issues for findings |
| Formal verification lane | `formal-verification.md` | `general-purpose`, `model: "opus"` | proof harnesses, models and proofs behind a frozen property file, uncommitted; never the property itself |
| Implementation lane | `implementation-lane.md` | `general-purpose`, `model: "sonnet"` (routine, fully specified) or `model: "opus"` (judgment) | code and tests, as an uncommitted diff in its worktree; the orchestrator commits |
| PR doctor | `pr-doctor.md` | `general-purpose`, `model: "opus"` | commits on its own PR branches; follow-up issues and thread resolves via `review-followup.sh` |
| Conflict lane | `conflict-lane.md` | `general-purpose`, `model: "opus"` | resolved markers, uncommitted; stops first on a `supersede-check.sh` SUPERSEDED-CANDIDATE |
| Supersede evidence | `supersede-evidence.md` | `general-purpose`, `model: "opus"` | tests (and at most the one missing guard) on a fresh branch from the base; a close-as-superseded recommendation, never a close |
| PR shepherd | `pr-shepherd.md` (`scripts/shepherd.sh`) | none: the main session runs it (it starts reviewers and routes repairs) | draft and ready marks, merges through `merge-pass.sh`, review verdicts, follow-up issues |
| Triage tick | `triage-tick.md` | `general-purpose`, `model: "haiku"` | one rerun per known-flake run; comments on the red-main tracking issue |
| Reviewer | `review.md` | `general-purpose`, `model: "opus"` (one per lane) | findings file |
| Cloud dispatch | `cloud-dispatch.md` (per-issue brief: `cloud-session-brief.md`; fixtures contract: `../device-cloud-handoff.md`; standard briefs kept in the target repo: `../briefs/implement.md`, `../briefs/repair.md`) | none: the main session runs it (subagents lack `RemoteTrigger`) | run-once routines, `cloud-sessions.tsv` |
| Cloud orchestrator (traveling mode) | `cloud-orchestrator.md` (contract: `../traveling-mode.md`) | none: owner-created routines (an hourly orchestrator plus label-triggered implement, repair and review workers) | labels, the state store, App broker requests for verdict statuses and merges |
