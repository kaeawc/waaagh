#!/usr/bin/env bats
# Doctrine contracts: the rules the orchestrator and its roles must keep stating, so an edit that
# drops one fails here. Run: bats docs.bats

setup() {
  load test_helper
  ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../../.." && pwd)"
  SKILL="$ROOT/skills/orchestrate/SKILL.md"
  ROLES="$ROOT/skills/orchestrate/roles"
}

has() { grep -qF -- "$2" "$1" || { echo "missing in ${1#"$ROOT"/}: $2"; return 1; }; }

@test "lanes are fresh and small per task, never resumed for new work (#21)" {
  has "$SKILL" "One fresh, small lane per task."
  has "$SKILL" "never hand a long-lived lane new work with \`SendMessage\`"
  has "$SKILL" "only to ask about the work it just returned"
  has "$SKILL" "never transcripts or full"
  has "$SKILL" "about 15 lines"
  has "$SKILL" "a PR gets one event watch"
  has "$ROLES/README.md" "Every pass is a fresh agent."
  has "$ROLES/_common.md" "Keep your final report short"
}

@test "an interim 'waiting on background work' stop is not acted on, and gates run inline (#22)" {
  has "$SKILL" "An interim stop is not a result."
  has "$SKILL" "no merge, no relaunch, no verdict"
  has "$SKILL" "final notification of the same task"
  has "$ROLES/_common.md" "never in the background"
  has "$ROLES/implementation-lane.md" "never background one"
  ! grep -q "backgrounded its work and idled has done nothing" "$SKILL"
}

@test "the campaign loop documents wrap-up (#23)" {
  has "$SKILL" "\`\"\$SCRIPTS/campaign.sh\" wrap-up on\`"
  has "$SKILL" "skip Plan (4) and Fill (6)"
  has "$SKILL" "drained=yes"
}

@test "lanes are claimed against duplicates and lanes re-verify state before asserting it (#24)" {
  has "$SKILL" "lane-claim.sh\" add"
  has "$ROLES/implementation-lane.md" "Search the open PRs for the issue number"
  # Every manifest that compiles a touched file is built, not only the nearest one (#316).
  has "$ROLES/implementation-lane.md" "Build every manifest that compiles a file you touched"
  has "$ROLES/implementation-lane.md" "swift build --package-path"
  has "$ROOT/skills/orchestrate/SKILL.md" "does not prove the aggregate build"
  has "$ROLES/implementation-lane.md" "On resume, first check whether the commit or PR"
  has "$ROOT/skills/orchestrate/subagent-hygiene.md" "A recorded lane is closed."
  has "$ROLES/_common.md" "re-read it with"
}

@test "generated-file conflicts go through regen-merge.sh (#25)" {
  has "$ROLES/rebase-bot.md" "regen-merge.sh --worktree"
  has "$SKILL" "Merge the base immediately"
  has "$ROLES/README.md" "generated-files.tsv"
}

@test "red main covers per-test timing budget breaches, and failing checks need logged evidence (#26)" {
  has "$SKILL" "**Per-test timing budgets.**"
  has "$SKILL" "Handle it like any red main (\`forward-fix.md\`)"
  has "$SKILL" "A lane saying \"infra\" is not evidence."
}

@test "forward fix: merging never stops; one lane owns a red main; releases from a verified-green SHA" {
  F="$ROOT/skills/orchestrate/forward-fix.md"
  has "$F" "Never stop or halt merging to main for any reason."
  has "$F" "A red or unknown main holds no merge."
  has "$F" "A PR whose own checks are red never merges, main green or red."
  has "$F" "The \`main-red\` issue is the claim."
  has "$F" "gh workflow run <workflow file> --ref <fix branch>"
  has "$F" "Measure over at least 30 days of PR runs"
  has "$F" "Post-merge workflows are not required checks"
  has "$F" "A release never freezes merging."
  has "$SKILL" "**Merging never stops** (\`forward-fix.md\`)"
  for f in "$ROLES/merge-bot.md" "$ROLES/triage-tick.md" "$ROLES/cloud-orchestrator.md" \
    "$ROOT/skills/orchestrate/traveling-mode.md" "$ROOT/skills/orchestrate/reporting.md" \
    "$ROOT/skills/orchestrate/release-freeze.md" "$ROOT/skills/orchestrate/templates/routines/orchestrator.txt" \
    "$ROOT/skills/orchestrate/templates/routines/triage.txt"; do
    has "$f" "forward-fix.md"
  done
  # The old rule is gone everywhere.
  ! grep -rn "holds merges\|red main holds\|MAIN_RED.*hold\|merge nothing; file one\|only that fix merges\|stay held until the default branch\|), and while the default branch is red\|holds at the limit" \
    "$ROOT/skills" "$ROOT/README.md" --include=*.md --include=*.txt --include=*.sh
}

@test "the desktop PR monitor call sequence is documented exactly (#27)" {
  has "$SKILL" "\`bind_pr\` with \`url\` = the full PR URL"
  has "$SKILL" "\`set_monitor\` with the same \`url\` plus at least one of \`auto_fix: true\`"
  has "$SKILL" "\`auto_archive_on_close: true\`"
  has "$SKILL" "needs no fix pass and no"
}

@test "traveling mode: labels start workers, one lease-held writer, verdicts as head-bound statuses" {
  T="$ROOT/skills/orchestrate/traveling-mode.md"
  has "$T" "A cloud session cannot start cloud sessions; labels can"
  has "$T" "the push must fast-forward"
  has "$T" "redoes its command from the start"
  has "$T" "pass stops without acting (\`skipped=store-unwritable\`)"
  has "$T" "pushed history never changes"
  has "$T" "worker-review has the App broker post the commit status \`orchestrate/review\`"
  has "$T" "GitHub refuses an author's own approval"
  has "$T" "Pushes made with Actions' \`GITHUB_TOKEN\` start no workflows"
  has "$T" "No credential is ever written to the store or to a prompt."
  has "$T" "starts a worker through that worker routine's own **GitHub event trigger** (#264)"
  has "$T" "**new private git repository**"
  has "$T" "**one folder per target repository**"
  has "$T" "The dedicated GitHub App merges (#265), never the session's own identity."
  has "$T" "Automation never creates the App, never creates, reads, rotates or stores the"
  has "$T" "A cloud session never sees the key or an installation token."
  has "$T" "\`actions/create-github-app-token\`"
  has "$T" "## Decisions and rejected options"
  [ "$(grep -cF "in one of two ways" "$T" || true)" -eq 0 ] || { echo "traveling-mode.md still offers two trigger paths"; return 1; }
  # The routine prompts live only in templates/routines/ (routines.sh renders them).
  RT="$ROOT/skills/orchestrate/templates/routines"
  has "$RT/implement.txt" "Exit at once, with no changes, unless it added the label cloud-dispatch"
  has "$RT/repair.txt" "Exit at once, with no changes, unless it added the label cloud-repair"
  has "$RT/review.txt" "Exit at once unless it added the label cloud-review"
  has "$RT/review.txt" "--sha <that SHA>"
  has "$RT/review.txt" "Never post that status with your own identity."
  has "$RT/orchestrator.txt" "merges only through the App broker"
  has "$RT/orchestrator.txt" "Never merge or post orchestrate/review with your own identity"
  has "$ROLES/cloud-orchestrator.md" "No session creates, enables or fires a"
  has "$ROOT/skills/orchestrate/routines.md" "Routines stay disabled while the owner is home"
  has "$SKILL" "\`traveling-mode.md\`"
  has "$ROLES/README.md" "\`cloud-orchestrator.md\`"
}

@test "formal verification prior art is linked, pins what it read, and keeps GPL code out (#484)" {
  FV="$ROOT/docs/formal-verification.md"
  PA="$ROOT/docs/formal-verification-prior-art.md"
  has "$FV" "(formal-verification-prior-art.md)"
  # Every source row names the full commit it was read at.
  rows=$(grep -c '^| `[a-z-]*/[a-z-]*`' "$PA")
  pinned=$(grep '^| `[a-z-]*/[a-z-]*`' "$PA" | grep -cE '`[0-9a-f]{40}`|\| same \|')
  [ "$rows" -ge 5 ] && [ "$rows" -eq "$pinned" ] || { echo "source rows $rows, pinned $pinned"; return 1; }
  has "$PA" "They are GPL-3.0. Reimplement the small ideas"
  # Every adopted item names the issue it lands in.
  awk '/^## Adopt/{a=1;next} /^## /{a=0} a && /^[0-9]+\. \*\*/' "$PA" >"$BATS_TEST_TMPDIR/adopt"
  [ "$(wc -l <"$BATS_TEST_TMPDIR/adopt")" -ge 5 ]
  ! grep -vE '#[0-9]+' "$BATS_TEST_TMPDIR/adopt" || { echo "an adopted item names no issue"; return 1; }
}

@test "hive-cloud-agent runs the launch checks: one issue, context pack, Snapshot hash (#459)" {
  H="$ROOT/skills/hive-cloud-agent/SKILL.md"
  has "$H" "hive-launch.sh\" one-issue --brief"
  has "$H" "hive-launch.sh\" context-pack"
  has "$H" "hive-launch.sh\" snapshot-check --repo"
  has "$H" "hive-launch.sh\" snapshot-record --repo"
  has "$H" "Never tell a worker to read a"
  has "$ROOT/README.md" "| \`hive-launch.sh\` |"
}

@test "one PR shepherd pass replaces hand-written merge, watch and review loops (#454)" {
  has "$SKILL" "\`roles/pr-shepherd.md\`"
  has "$ROLES/pr-shepherd.md" "the moment the"
  has "$ROLES/pr-shepherd.md" "Never keep verdicts in a scratchpad file"
  has "$ROLES/README.md" "\`pr-shepherd.md\`"
  export ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state"
  run "$ROOT/skills/orchestrate/scripts/tick.sh" init --repo o/r
  [ "$status" -eq 0 ]
  has "$ORCHESTRATE_STATE_DIR/o__r/tick.md" "roles/pr-shepherd.md"
  ! grep -q "READY rows go to the merge bot" "$ORCHESTRATE_STATE_DIR/o__r/tick.md"
}
