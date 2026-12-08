#!/usr/bin/env bats
# pr-ready.sh and a stacked base (#410): with --base naming a branch other than the default, every
# row BLOCKs when that base's own PR already merged or closed, or the branch is gone, and names the
# retarget command; an open base PR changes nothing; the default branch is never looked up as a
# stacked base. Stubbed gh. Run: bats scripts/pr-ready-stacked.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  FX="$BATS_TEST_TMPDIR/fx"; mkdir -p "$FX" "$BATS_TEST_TMPDIR/bin"
  # $FX/base-prs.json: the PRs whose head is the stacked base `feat`; $FX/branch-gone: the branch 404s;
  # $FX/base-fail: the base PR read fails; $FX/prs.json: the open PR list.
  cat >"$BATS_TEST_TMPDIR/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$FX/calls"
case "$*" in
  "api user") echo '{"login":"me"}' ;;
  "api repos/o/r") [ ! -f "$FX/default-fail" ] || { echo "HTTP 502: Bad Gateway" >&2; exit 1; }
    echo '{"default_branch":"main"}' ;;
  *rules/branches*) echo '[]' ;;
  "api repos/o/r/pulls?head=o:feat&state=all&per_page=20"*)
    [ ! -f "$FX/base-fail" ] || { echo "HTTP 404: Not Found" >&2; exit 1; }
    cat "$FX/base-prs.json" 2>/dev/null || echo '[]' ;;
  "api repos/o/r/branches/feat/protection"*) echo "HTTP 404: Not Found" >&2; exit 1 ;;
  "api repos/o/r/branches/feat"*) [ ! -f "$FX/branch-gone" ] || { echo "HTTP 404: Not Found" >&2; exit 1; }
    if [ -f "$FX/branch-body" ]; then cat "$FX/branch-body"; else jq -n --arg t "$(cat "$FX/tip" 2>/dev/null || echo aaa)" --argjson p "$(cat "$FX/protected" 2>/dev/null || echo false)" \
      '{protected: $p, commit: {sha: $t}}'; fi ;;
  "api repos/o/r/branches/"*) echo '{"protected":false}' ;;
  *graphql*) d='"defaultBranchRef":{"name":"main"},'; [ ! -f "$FX/default-fail" ] || d=""
    echo '{"data":{"repository":{'"$d"'"p7":{"reviewThreads":{"pageInfo":{"hasNextPage":false},"nodes":[]}}}}}' ;;
  "pr list"*) cat "$FX/prs.json" ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/gh"
  export FX PATH="$BATS_TEST_TMPDIR/bin:$PATH" ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state" ORCHESTRATE_NOW=1790510400
  OKC='[{"name":"build","conclusion":"SUCCESS","startedAt":"2026-09-27T01:00:00Z"}]'
  # shellcheck source=pr_fixture.bash
  source "${BATS_TEST_DIRNAME}/pr_fixture.bash"
  pr_fixture_row 7 me false false MERGEABLE "$OKC" '[]' '{"baseRefName":"feat"}' | jq -s . >"$FX/prs.json"
}

ready() { run "$SCRIPTS/pr-ready.sh" --repo o/r --author me "$@"; }
row() { printf '%s\n' "$output" | awk -F'\t' -v n="$1" '$1 == n { print $2 "\t" $6 }'; }
prs_calls() { grep -c '^api repos/o/r/pulls?head=' "$FX/calls" || true; }

@test "a base PR that merged BLOCKs the row with the retarget command" {
  echo '[{"number":5,"state":"closed","merged_at":"2026-12-01T00:00:00Z","head":{"sha":"aaa"},"base":{"ref":"main"},"closed_at":"2026-12-01T00:00:00Z"}]' >"$FX/base-prs.json"
  ready --base feat
  [ "$status" -eq 0 ]
  [ "$(row 7)" = $'BLOCK\tbase-merged:#5 base=feat retarget: gh pr edit 7 --base main' ]
  [[ "$output" == *"open=1 ready=0"* ]]
}

@test "a base PR closed without merging BLOCKs the same way" {
  echo '[{"number":6,"state":"closed","merged_at":null,"head":{"sha":"aaa"},"base":{"ref":"main"},"closed_at":"2026-12-01T00:00:00Z"}]' >"$FX/base-prs.json"
  ready --base feat
  [ "$(row 7)" = $'BLOCK\tbase-closed:#6 base=feat retarget: gh pr edit 7 --base main' ]
}

@test "a base branch that is gone, with no PR from it, BLOCKs" {
  touch "$FX/branch-gone"
  ready --base feat
  # The policy read of the gone branch fails too, so that reason rides along.
  [ "$(row 7)" = $'BLOCK\tbase-gone base=feat retarget: gh pr edit 7 --base main (or the branch feat was merged into) policy=unknown' ]
}

@test "an open base PR does not change the verdict, and costs one extra read for the pass" {
  echo '[{"number":5,"state":"open","merged_at":null,"closed_at":null},{"number":4,"state":"closed","merged_at":"2026-11-01T00:00:00Z","closed_at":"2026-11-01T00:00:00Z"}]' >"$FX/base-prs.json"
  ready --base feat
  [ "$(row 7)" = $'READY\t-' ]
  [ "$(prs_calls)" -eq 1 ]
}

@test "a base branch with no PR that still exists is not blocked" {
  ready --base feat
  [ "$(row 7)" = $'READY\t-' ]
}

@test "an unreadable base PR list BLOCKs as stacked-base=unknown, never READY" {
  touch "$FX/base-fail"
  ready --base feat
  [ "$(row 7)" = $'BLOCK\tstacked-base=unknown' ]
}

@test "the base keeps its other reasons next to the stacked one" {
  echo '[{"number":5,"state":"closed","merged_at":"2026-12-01T00:00:00Z","head":{"sha":"aaa"},"base":{"ref":"main"},"closed_at":"2026-12-01T00:00:00Z"}]' >"$FX/base-prs.json"
  pr_fixture_row 7 me false false CONFLICTING "$OKC" '[]' '{"baseRefName":"feat"}' | jq -s . >"$FX/prs.json"
  ready --base feat
  [ "$(row 7)" = $'BLOCK\tbase-merged:#5 base=feat retarget: gh pr edit 7 --base main conflict' ]
}

@test "pin: the default branch as base is READY and the base PR is never read" {
  pr_fixture_row 7 me false false MERGEABLE "$OKC" | jq -s . >"$FX/prs.json"
  echo '[{"number":5,"state":"closed","merged_at":"2026-12-01T00:00:00Z"}]' >"$FX/base-prs.json"
  ready
  [ "$(row 7)" = $'READY\t-' ]
  ready --base main
  [ "$(row 7)" = $'READY\t-' ]
  [ "$(prs_calls)" -eq 0 ]
}

@test "no PR on the stacked base: nothing is read for it" {
  pr_fixture_row 7 me false false MERGEABLE "$OKC" | jq -s . >"$FX/prs.json"
  ready --base feat
  [ "$(prs_calls)" -eq 0 ]
}

@test "a protected base with a merged PR is live (develop): READY" {
  echo '[{"number":5,"state":"closed","merged_at":"2026-12-01T00:00:00Z","head":{"sha":"aaa"},"base":{"ref":"main"},"closed_at":"2026-12-01T00:00:00Z"}]' >"$FX/base-prs.json"
  echo true >"$FX/protected"
  ready --base feat
  [ "$(row 7)" = $'READY\t-' ]
}

@test "an unprotected base whose tip moved past the merged head is live: READY" {
  echo '[{"number":5,"state":"closed","merged_at":"2026-12-01T00:00:00Z","head":{"sha":"aaa"},"base":{"ref":"main"},"closed_at":"2026-12-01T00:00:00Z"}]' >"$FX/base-prs.json"
  echo bbb >"$FX/tip"
  ready --base feat
  [ "$(row 7)" = $'READY\t-' ]
}

@test "retarget names the base PR's own base branch, not the default (three-level stack)" {
  echo '[{"number":5,"state":"closed","merged_at":"2026-12-01T00:00:00Z","head":{"sha":"aaa"},"base":{"ref":"lower"},"closed_at":"2026-12-01T00:00:00Z"}]' >"$FX/base-prs.json"
  ready --base feat
  [ "$(row 7)" = $'BLOCK\tbase-merged:#5 base=feat retarget: gh pr edit 7 --base lower' ]
}

@test "a gone base whose PR is known retargets to that PR's base" {
  echo '[{"number":5,"state":"closed","merged_at":"2026-12-01T00:00:00Z","head":{"sha":"aaa"},"base":{"ref":"lower"},"closed_at":"2026-12-01T00:00:00Z"}]' >"$FX/base-prs.json"
  touch "$FX/branch-gone"
  ready --base feat
  [[ "$(row 7)" == $'BLOCK\tbase-gone base=feat retarget: gh pr edit 7 --base lower'* ]]
}

@test "the newest closed PR is the base's own: a later closed-unmerged one beats an older merged one" {
  echo '[{"number":3,"state":"closed","merged_at":"2026-11-01T00:00:00Z","head":{"sha":"old"},"base":{"ref":"main"},"closed_at":"2026-11-01T00:00:00Z"},{"number":9,"state":"closed","merged_at":null,"head":{"sha":"aaa"},"base":{"ref":"main"},"closed_at":"2026-12-02T00:00:00Z"}]' >"$FX/base-prs.json"
  ready --base feat
  [ "$(row 7)" = $'BLOCK\tbase-closed:#9 base=feat retarget: gh pr edit 7 --base main' ]
}

@test "a malformed branch answer is unknown, never live" {
  echo '[{"number":5,"state":"closed","merged_at":"2026-12-01T00:00:00Z","head":{"sha":"aaa"},"base":{"ref":"main"},"closed_at":"2026-12-01T00:00:00Z"}]' >"$FX/base-prs.json"
  echo '"junk"' >"$FX/branch-body"
  ready --base feat
  [[ "$(row 7)" == $'BLOCK\tstacked-base=unknown'* ]]
}

@test "no --base and an unreadable default branch is still an error with no verdicts" {
  touch "$FX/default-fail"
  ready
  [ "$status" -eq 3 ]
  [[ "$output" == *"default branch of o/r could not be read"* ]]
  [[ "$output" == *"HTTP 502"* ]]
  ready --base feat
  [ "$status" -eq 0 ]
  # --base with an unreadable default branch is BLOCK stacked-base=unknown, never READY (#510)
  [ "$(row 7)" = $'BLOCK\tstacked-base=unknown' ]
}

@test "the default branch named by the thread query costs no read of its own" {
  pr_fixture_row 7 me false false MERGEABLE "$OKC" | jq -s . >"$FX/prs.json"
  ready --base main
  [ "$(row 7)" = $'READY\t-' ]
  [ "$(grep -c '^api repos/o/r\( --include\)\?$' "$FX/calls" || true)" -eq 0 ]
}

MERGED_BASE='[{"number":5,"state":"closed","merged_at":"2026-12-01T00:00:00Z","head":{"sha":"aaa"},"base":{"ref":"main"},"closed_at":"2026-12-01T00:00:00Z"}]'

@test "a WAIT row that becomes a stacked BLOCK prints no threads= (its threads were never read)" {
  echo "$MERGED_BASE" >"$FX/base-prs.json"
  { pr_fixture_row 7 me false false MERGEABLE "$OKC" '[]' '{"baseRefName":"feat"}'
    pr_fixture_row 8 me false false UNKNOWN "$OKC" '[]' '{"baseRefName":"feat"}'; } | jq -s . >"$FX/prs.json"
  ready --base feat
  [ "$(row 8)" = $'BLOCK\tbase-merged:#5 base=feat retarget: gh pr edit 8 --base main mergeable=UNKNOWN' ]
  ready --base feat --no-threads
  [[ "$(row 8)" != *threads=* ]]
}

@test "a WAIT-only pass on a finished base BLOCKs without threads=unknown" {
  echo "$MERGED_BASE" >"$FX/base-prs.json"
  pr_fixture_row 8 me false false UNKNOWN "$OKC" '[]' '{"baseRefName":"feat"}' | jq -s . >"$FX/prs.json"
  ready --base feat
  [[ "$(row 8)" == BLOCK* ]]
  [[ "$(row 8)" != *threads=* ]]
}

@test "a held PR alone on a finished base is not ready-but-skipped, and stays held" {
  echo "$MERGED_BASE" >"$FX/base-prs.json"
  pr_fixture_row 7 me false false MERGEABLE "$OKC" '[{"name":"hold"}]' '{"baseRefName":"feat"}' | jq -s . >"$FX/prs.json"
  ready --base feat
  [ "$status" -eq 0 ]
  [[ "$(row 7)" == SKIP* ]]
  [[ "$output" != *ready-but-skipped* ]]
  [ "$(prs_calls)" -eq 1 ]
}

@test "pin: a held PR on a live base is still ready-but-skipped" {
  pr_fixture_row 7 me false false MERGEABLE "$OKC" '[{"name":"hold"}]' '{"baseRefName":"feat"}' | jq -s . >"$FX/prs.json"
  ready --base feat
  [[ "$output" == *ready-but-skipped=1* ]]
}

@test "pin: an ordinary stacked BLOCK on a READY row is unchanged, with no threads= next to it" {
  echo "$MERGED_BASE" >"$FX/base-prs.json"
  ready --base feat
  [ "$(row 7)" = $'BLOCK\tbase-merged:#5 base=feat retarget: gh pr edit 7 --base main' ]
}
