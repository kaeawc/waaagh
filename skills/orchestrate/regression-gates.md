# Regression and device gates

Three gates between "a lane says it is done" and "it is on main and reported". `SKILL.md` points
here from the PR lifecycle, the merge policy and evidence discipline. Learned on the auto-mobile
campaign (2026-11-06/07):

- A merged PR's review findings were resolved after its one review round without asking whether
  any was a regression. One was, and it reached main.
- A manual-test round found two device regressions (Duo inner panel `sendKeys`, `systemTray`).
  The orchestrator said their fix PR "needs no simulator re-check". Only a device run had caught
  the bug, so only a device run could confirm the fix; the PR was held and rechecked on a device.
- The orchestrator reported a PR as merged while it was still open.

## 1. Regression check before resolving review findings

Before any review finding is resolved, filed as a follow-up, or answered "not applicable", ask of
each one: **is this a regression of existing behaviour?** That is, does the PR break something
that worked on the base branch (a caller, a default, an ordering, a platform path), as opposed to a
flaw in new code or a missed improvement?

- **Yes:** hold the PR (no merge, no `follow-up #N`) and fix it on this PR first, even after the
  fix pass is consumed and even in the fast path. This is the one exception to "one review round,
  then follow-up issues" (`review-followup.sh`, `roles/pr-doctor.md`). If the PR cannot be fixed
  in this pass, report it as held with the finding; never merge it.
- **No:** handle it as usual: fix pass, follow-up issue, or a reasoned reply.
- **Unsure:** treat it as yes until a read of the base branch's code path says otherwise.

The reviewer marks every finding `regression: yes|no` with the evidence (`roles/review.md`); the
PR doctor checks the mark before it files or resolves any thread, first round or later.

## 2. Device evidence for fixes of device-found regressions

A PR that fixes a regression found on a device (a manual-test round, a device verification run, a
physical-device report) may merge only after a device run on **its current head** passes. CI, a
unit test or a simulator-free review is not evidence for it; "needs no device re-check" is never
the orchestrator's call for such a PR.

The hold is the `needs-device-recheck` label plus a record in `<state dir>/device-recheck/`
(`scripts/device-recheck.sh`):

```bash
"$SCRIPTS/device-recheck.sh" scan  --repo <o/r> --pr <n>   # when the PR opens or its body changes
"$SCRIPTS/device-recheck.sh" check --repo <o/r> --pr <n>   # before every merge; exit 3 = held
"$SCRIPTS/device-recheck.sh" pass  --repo <o/r> --pr <n> --head <sha> --device "<device/serial>" \
  --evidence "<what ran and passed>"                     # or `fail` with what failed
```

- `scan` holds a PR automatically when its body says `Closes/Fixes/Resolves/Part of #M` and
  issue M carries a manual-test regression label (`manual-test-regression`, `device-regression`;
  `ORCHESTRATE_DEVICE_REGRESSION_LABELS`). Label such issues when the manual-test round files them.
  `hold --reason ... [--issue M]` sets it by hand when the issue lacks the label.
- `check` is read-only and authoritative: held when the label is on, a record is held or failed, a
  linked regression issue has no passing recheck, or the recheck passed on an older head (a push
  after the recheck needs a new one; `scan` re-labels it). An unreadable PR or issue (exit 4)
  counts as held.
- The recheck runs on a device lane (`roles/verification.md`, `device-lock.sh`) built from the
  PR head, not from main. `pass` refuses a head that is not the PR's current head, posts the
  result on the PR and on each linked regression issue, then removes the label. `fail` posts the
  same way and keeps the hold. A rerun after a failed post (exit 5) posts only what is missing.
- The merge loop honours it: `pr-ready.sh --exclude-label needs-device-recheck` keeps labelled
  PRs out of the READY rows, and the merge bot runs `check` before each `pr-merge.sh`
  (`roles/merge-bot.md`), which also catches a head that moved after the recheck.
- A merge-loop hold kept for the recheck goes in the hold file with its release condition:
  `hold.sh add --repo <o/r> --pr <n> --until device-recheck --reason "<what must pass>"`. After
  `pass`, `hold.sh check --release` frees it (or `hold.sh release --pr <n>`), and only that writes
  the release to `holds.log`. A hold whose recheck passed but whose line stayed shows up at the
  next tick as `hold-stale` (#196: a verified fix sat unmerged 33 h behind a released-in-the-log
  hold).

## 3. Delegated reports are claims

Before relaying "merged", "closed", "verified" or "no device check needed" to the owner (tick
report, final report, issue comment), confirm it with one cheap read of the source of truth
(`scripts/claim-check.sh`; exit 0 confirmed, 3 refuted, 4 unverified):

| Claim from a lane or bot | Confirm with |
|---|---|
| PR N merged | `claim-check.sh merged --pr N` |
| issue N closed (as completed / not planned) | `claim-check.sh closed --issue N [--reason completed]` |
| PR or issue still open | `claim-check.sh open --pr N` / `--issue N` |
| verified / evidence posted | `claim-check.sh evidence --pr N --match "<marker or phrase>" [--since ISO]` |
| no device check needed / device verified | `claim-check.sh device-clear --pr N` |

Refuted: report the source's state, not the claim, and fix whatever relied on it (the counters,
the decision queue, the lane's next step). Unverified: say "unconfirmed" and check again next tick;
never relay it as fact. `pr-merge.sh` exit 0 is itself a read of the PR state, so a merge you ran
needs no second check; a merge a lane or bot reports does.

## 4. Approval-file gates go stale on every merge

An approval-file gate is a CI job that compares what the code produces (screenshots, snapshots,
API dumps) with approvals a lane committed. The approvals are keyed to the base they were made on,
so **every merge to the default branch can make every open PR's approvals stale**: each green PR
then needs the repo's approve command run again on its head merged with the new base. Budget for
it: in the merge pass, a PR whose only red check is the approval gate is a `refresh` row, not a
blocked one, and `scripts/approval-refresh.sh` clears it.

```bash
"$SCRIPTS/approval-refresh.sh" --repo <o/r> --pr <n> [--cmd '<approve command>'] [--dry-run]
```

- Per-repo config, next to the other state: `<state dir>/approval-refresh.env` with
  `APPROVE_CMD=...`, `APPROVALS_FILE=...` and/or `APPROVALS_DIR=...` (relative to the worktree
  root; at least one is required: they are the only paths a run may change or stage) and
  `APPROVAL_CHECK=...`
  (the gate's check name, which `merge-pass.sh` uses to sort `refresh` rows from `blocked` ones;
  without it nothing changes).
- It reuses the worktree already checked out on the PR's head branch (never a second one for the
  same branch), else creates one at `wt-root.sh path approval-refresh-<n>`. A reused worktree must
  be clean and at the PR head (one that only trails it is fast-forwarded; one ahead of it or
  diverged is `failed`). A lane's worktree is used only while the lane is idle: a fresh PR claim,
  or any process working under the worktree, refuses the run. A run holds the worktree through a
  kernel flock on a file in its git dir (`approval-refresh.flock`, freed when the run ends however
  it ends; a second run reports `failed` at once, or after `ORCHESTRATE_APPROVAL_REFRESH_WAIT`
  seconds when that is set), and fails if
  anything outside the approvals paths changes during the run. It merges the base in
  (a conflict aborts the merge and reports `failed`, never a half-merged tree); runs the approve
  command; prints one line: `refreshed | unchanged | stale-removed | failed`, with `truncated`
  when it applies, and the commit and push commands for you, staging only the approvals paths
  (it commits and pushes nothing).
- The approve command prints a JSON list of entries, each with a `status`: `unchanged` (the
  approval already matched) or another value such as `approved` or `changed` (the command wrote a
  new approval). Parser rules: **a truncated list** (cut mid-JSON, as long output often is) is not
  an error: the complete entries are used and `truncated` is reported. **Every entry unchanged**
  means the approvals file is stale: the file is removed (only that path) and the result is
  `stale-removed`, instead of the PR staying red. A truncated list never removes the file, since
  the entries that were cut off could be changed ones; rerun with a command that prints less.
- The printed commit is path-limited (`git commit -m ... -- <approvals paths>`), so anything else already staged in that worktree stays out of it.
- The base merge: the run reads the tip of `origin/<base>` once and merges that SHA, so a fetch in the shared repo meanwhile changes nothing. A merge git refuses (for example over a staged edit) fails with `merge of origin/<base> refused, nothing changed`. A conflicted merge is aborted and fails (`merge aborted, tree clean`); when a local edit blocks `merge --abort` (an edit of any file the merge touched, not only the conflicted one), the failure line says `merge --abort refused` and `the merge of origin/<base> is still in progress`, and every rerun fails until you save that edit and run `git -C <worktree> merge --abort`. A lane's staged edit of another file during a conflicted merge is reset by the abort (a documented residual, `models/approval-refresh-rollback`).
- A run that fails after the base merge (approve command, unexpected shape, a change outside the approvals paths, a kill) restores the approvals paths and moves HEAD back to the commit the base merge was made on (the PR head, or a commit someone made just before the merge, which stays) with `reset --keep`, never `--hard`: edits anyone else made during the run are left alone, and a HEAD that moved during the run (someone committed) is not reset. The approvals paths must still be as clean as the dirty check saw them when the approve command is about to run; if they changed after the dirty check, the run fails before the command runs (`the approvals paths changed after the dirty check, before the approve command ran`) and leaves them as they are. They are not restored either when they changed after the approve command exited (another writer: a change made while the command runs cannot be told from its own), and the failure line says so. When `reset --keep` refuses (a local edit touches a file the base merge changed), the merge commit stays and every rerun fails until you push it or reset it; the failure line names the commit and gives both commands. A signal runs the same rollback and exits 143 (TERM), 130 (INT) or 129 (HUP) with no result line; from the first signal on, TERM, INT and HUP are ignored, so a second one cannot leave the rollback half done. A successful run keeps the merge commit and the approvals for you to push.
- `APPROVALS_FILE` and `APPROVALS_DIR` are literal paths: values with `*`, `?`, `[` or `\`, or starting with `:`, are refused. `APPROVALS_DIR` may not be `.`, absolute, contain `..` or resolve to the worktree root, and the result line lists the files changed inside it (count and up to five names) so you see what you will commit. A worktree with uncommitted changes is refused with the paths named.

## 5. Models are checked in CI

The TLA+ models under `models/` (#478) are a gate, in `.github/workflows/models.yml` (#487):

- **Every configuration is checked.** `models/check-all.sh` runs TLC (a pinned `tla2tools.jar`
  kept as an asset of a `toolchain-*` pre-release of this repository, checksum checked: upstream's
  v1.8.0 is rolling) on each `.cfg` and compares the result with `models/expected.tsv`: `pass` for
  the designs that must hold (the fixes, and the pre-fix design where it is shown to hold),
  `violation` for the old designs whose counterexample is the evidence. A `violation` row names
  the invariant it must violate, and a different one (TypeOK included) fails. A configuration
  that passes when a violation was expected is as much a failure as the reverse. Rows are in tier
  `ci` (pushes to main, and PRs that touch `models/`, a covered script or the workflow) or `slow`
  (`--tier all`, the workflow's manual run). A `.cfg` with no row, or a row with no `.cfg`, fails
  the job.
- **A model must not go stale.** `models/coverage.tsv` maps each model directory to the scripts it
  models. `models/stale-guard.sh` fails a PR that changes a covered script while nothing under its
  model directory changed. Either update the model (and its `expected.tsv` rows), or, when the
  change cannot affect what the model models (a usage string, a comment, an unrelated function),
  put a line `model-unaffected: <reason>` in the PR body (it may be indented or a `- ` bullet).
  An empty reason, or the literal `<reason>`, does not count. The check is its own workflow
  (`model-guard.yml`) and re-runs when the body is edited. A lane that touches a covered script
  writes that line, or the model change, in its PR before review.
- **Review rule, not a CI check.** A new script that takes a lock or mutates shared state should
  get a `coverage.tsv` row and a model, or a PR line saying why not. Nothing enforces this:
  `stale-guard.sh` looks only at scripts already listed in `coverage.tsv`.

## 6. Cargo runs through the heavy-build slot

Cargo defaults to one rustc job per CPU, per process, so parallel Rust lanes stacked to load 50+ on
a 16-CPU host (#450). `scripts/gate-slot.sh` sends `cargo build`, `test`, `nextest`, `clippy`, `doc`
and `check` (also behind `env` or a path such as `/x/cargo`) to `scripts/heavy-build-slot.sh`, the
slot Gradle and Xcode use; `cargo fmt`, `metadata`, `tree` and the rest are not routed. The slot
exports `CARGO_BUILD_JOBS`: `$HEAVY_BUILD_CARGO_JOBS`, else half the CPUs (at least 2, and 2 when
the count cannot be read), because lanes still compile outside the gate. A `CARGO_BUILD_JOBS` the
caller set is kept. Lanes run cargo through `gate-slot.sh`. `scripts/build-dirs.tsv` carries an
opt-in `CARGO_TARGET_DIR` line; `target/` is lane-private already. `host-load.sh` names rustc in
its hint when it leads the CPU table.
