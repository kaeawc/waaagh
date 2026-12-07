#!/usr/bin/env bats
# pr-merge.sh and a stacked base (#410): a PR whose base is not the default branch is refused with
# exit 15 when that base's own PR already merged or closed, or the branch is gone, in every mode
# and with nothing merged; an open base PR does not refuse; a default-branch base reads nothing
# extra. Stubbed gh. Run: bats scripts/pr-merge-stacked.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  FX="$BATS_TEST_TMPDIR/fx"; mkdir -p "$FX" "$BATS_TEST_TMPDIR/bin"
  export FX PATH="$BATS_TEST_TMPDIR/bin:$PATH" ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state"
  export ORCHESTRATE_AUTHOR=me ORCHESTRATE_NOW=1790510400 ORCHESTRATE_READ_SLEEP=0
  unset ORCHESTRATE_DIRECT_MERGE ORCHESTRATE_MERGE_SENSITIVE ORCHESTRATE_FAST_PATH_OVER ORCHESTRATE_ADMIN_MERGE ORCHESTRATE_REVIEW_BOT_LOGIN ORCHESTRATE_REVIEW_TRIGGER ORCHESTRATE_REVIEW_CHECK
  STATE="$ORCHESTRATE_STATE_DIR/o__r"
  # $FX/pr-base: the PR's base (default main); base-prs.json: the PRs whose head is `feat`;
  # branch-gone / base-fail: the branch 404s / the base PR read fails.
  cat >"$BATS_TEST_TMPDIR/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$FX/calls"
HEAD=abcdef0123456789abcdef0123456789abcdef01
B=$(cat "$FX/pr-base" 2>/dev/null || echo main)
case "$*" in
  "api repos/o/r"|"api repos/o/r "*) [ ! -f "$FX/default-fail" ] || { echo "HTTP 502: Bad Gateway" >&2; exit 1; }
    echo '{"default_branch":"main"}' ;;
  *rules/branches*) echo '[]' ;;
  "api repos/o/r/pulls?head=o:feat&state=all&per_page=20"*)
    [ ! -f "$FX/base-fail" ] || { echo "HTTP 404: Not Found" >&2; exit 1; }
    cat "$FX/base-prs.json" 2>/dev/null || echo '[]' ;;
  "api repos/o/r/branches/feat"*) [ ! -f "$FX/branch-gone" ] || { echo "HTTP 404: Not Found" >&2; exit 1; }
    if [ -f "$FX/branch-body" ]; then cat "$FX/branch-body"; else jq -n --arg t "$(cat "$FX/tip" 2>/dev/null || echo aaa)" --argjson p "$(cat "$FX/protected" 2>/dev/null || echo false)" \
      '{protected: $p, commit: {sha: $t}}'; fi ;;
  "api repos/o/r/branches/"*) echo '{"protected":false}' ;;
  *graphql*) echo '{"data":{"repository":{"p1":{"reviewThreads":{"pageInfo":{"hasNextPage":false},"nodes":[]}}}}}' ;;
  "api repos/o/r/pulls/1/reviews"*|"api repos/o/r/issues/1/comments"*) echo '[]' ;;
  "api repos/o/r/pulls/1 "*) echo "$B" ;;
  "api repos/o/r/compare/"*) echo 0 ;;
  "api --paginate repos/o/r/pulls/1/files"*) printf 'src/a.kt\n' ;;
  "pr list"*) jq -n --arg h "$HEAD" --arg b "$B" '[{number: 1, author: {login: "me"}, isDraft: false,
      isCrossRepository: false, baseRefName: $b, headRefOid: $h, mergeable: "MERGEABLE", labels: [],
      statusCheckRollup: [{name: "build", conclusion: "SUCCESS"}]}]' ;;
  "pr merge"*) echo MERGED >"$FX/merged" ;;
  "pr view"*) if [ -f "$FX/merged" ]; then echo '{"state":"MERGED","mergeCommit":{"oid":"feedface"}}'
    else jq -n --arg h "$HEAD" --arg b "$B" '{state: "OPEN", isDraft: false, baseRefName: $b,
      isCrossRepository: false, headRefOid: $h, author: {login: "me"}, mergeable: "MERGEABLE", autoMergeRequest: null}'; fi ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/gh"
  echo feat >"$FX/pr-base"
}

pm() { run "$SCRIPTS/pr-merge.sh" --repo o/r --pr 1 --head abcdef0 "$@"; }
merges() { grep -c '^pr merge' "$FX/calls" || true; }

@test "a base PR that merged is refused with exit 15, the retarget command, and nothing merged" {
  echo '[{"number":5,"state":"closed","merged_at":"2026-12-01T00:00:00Z","head":{"sha":"aaa"},"base":{"ref":"main"},"closed_at":"2026-12-01T00:00:00Z"}]' >"$FX/base-prs.json"
  pm
  [ "$status" -eq 15 ]
  [[ "$output" == *"base-merged:#5 base=feat"* ]]
  [[ "$output" == *"gh pr edit 1 --base main"* ]]
  grep -q $'\trefused stacked: base-merged:#5 base=feat' "$STATE/merges.log"
  [ "$(merges)" -eq 0 ]
}

@test "a base PR closed unmerged is refused the same way, also in direct mode" {
  echo '[{"number":6,"state":"closed","merged_at":null,"head":{"sha":"aaa"},"base":{"ref":"main"},"closed_at":"2026-12-01T00:00:00Z"}]' >"$FX/base-prs.json"
  ORCHESTRATE_DIRECT_MERGE=1 pm --evidence "owner: stacked on an open base"
  [ "$status" -eq 15 ]
  [[ "$output" == *"base-closed:#6"* ]]
  [ "$(merges)" -eq 0 ]
}

@test "a base branch that is gone is refused with exit 15" {
  touch "$FX/branch-gone"
  pm
  [ "$status" -eq 15 ]
  [[ "$output" == *"base-gone base=feat"* ]]
  [ "$(merges)" -eq 0 ]
}

@test "an unreadable base is exit 9, nothing attempted" {
  touch "$FX/base-fail"
  pm
  [ "$status" -eq 9 ]
  [[ "$output" == "unverified: the base feat"* ]]
  [ "$(merges)" -eq 0 ]
}

@test "an open base PR is not refused by this rule (direct mode merges)" {
  echo '[{"number":5,"state":"open","merged_at":null,"closed_at":null}]' >"$FX/base-prs.json"
  ORCHESTRATE_DIRECT_MERGE=1 pm --evidence "owner: stacked on an open base"
  [ "$status" -eq 0 ]
  [ "$(merges)" -eq 1 ]
}

@test "pin: a default-branch base merges as before and no base PR is read" {
  echo main >"$FX/pr-base"
  echo '[{"number":5,"state":"closed","merged_at":"2026-12-01T00:00:00Z"}]' >"$FX/base-prs.json"
  pm
  [ "$status" -eq 0 ]
  [ "$(merges)" -eq 1 ]
  [ "$(grep -c '^api repos/o/r/pulls?head=' "$FX/calls" || true)" -eq 0 ]
}

@test "a protected base with a merged PR is live (develop): not refused" {
  echo '[{"number":5,"state":"closed","merged_at":"2026-12-01T00:00:00Z","head":{"sha":"aaa"},"base":{"ref":"main"},"closed_at":"2026-12-01T00:00:00Z"}]' >"$FX/base-prs.json"
  echo true >"$FX/protected"
  ORCHESTRATE_DIRECT_MERGE=1 pm --evidence "owner: develop is live"
  [ "$status" -eq 0 ]
  [ "$(merges)" -eq 1 ]
}

@test "an unprotected base whose tip moved past the merged head is live: not refused" {
  echo '[{"number":5,"state":"closed","merged_at":"2026-12-01T00:00:00Z","head":{"sha":"aaa"},"base":{"ref":"main"},"closed_at":"2026-12-01T00:00:00Z"}]' >"$FX/base-prs.json"
  echo bbb >"$FX/tip"
  ORCHESTRATE_DIRECT_MERGE=1 pm --evidence "owner: base has newer commits"
  [ "$status" -eq 0 ]
  [ "$(merges)" -eq 1 ]
}

@test "the refusal names the base PR's own base branch" {
  echo '[{"number":5,"state":"closed","merged_at":"2026-12-01T00:00:00Z","head":{"sha":"aaa"},"base":{"ref":"lower"},"closed_at":"2026-12-01T00:00:00Z"}]' >"$FX/base-prs.json"
  pm
  [ "$status" -eq 15 ]
  [[ "$output" == *"Retarget: gh pr edit 1 --base lower" ]]
}

@test "a gone base with no PR says to retarget to where it merged, default if unknown" {
  touch "$FX/branch-gone"
  pm
  [ "$status" -eq 15 ]
  [[ "$output" == *"--base main (or the branch feat was merged into)" ]]
}

@test "the newest closed PR is the base's own (closed-unmerged after merged)" {
  echo '[{"number":3,"state":"closed","merged_at":"2026-11-01T00:00:00Z","head":{"sha":"old"},"base":{"ref":"main"},"closed_at":"2026-11-01T00:00:00Z"},{"number":9,"state":"closed","merged_at":null,"head":{"sha":"aaa"},"base":{"ref":"main"},"closed_at":"2026-12-02T00:00:00Z"}]' >"$FX/base-prs.json"
  pm
  [ "$status" -eq 15 ]
  [[ "$output" == *"base-closed:#9"* ]]
}

@test "a malformed branch answer is exit 9, never live" {
  echo '[{"number":5,"state":"closed","merged_at":"2026-12-01T00:00:00Z","head":{"sha":"aaa"},"base":{"ref":"main"},"closed_at":"2026-12-01T00:00:00Z"}]' >"$FX/base-prs.json"
  echo '"junk"' >"$FX/branch-body"
  pm
  [ "$status" -eq 9 ]
  [ "$(merges)" -eq 0 ]
}

@test "a default branch that stays unreadable after the bounded retries is exit 9, nothing merged" {
  echo main >"$FX/pr-base"
  touch "$FX/default-fail"
  pm
  [ "$status" -eq 9 ]
  [[ "$output" == "unverified: the default branch"* ]]
}
