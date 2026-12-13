#!/usr/bin/env bats
# pr-merge.sh --route-red (#666): a per-PR merge loop stops polling a PR that is red with nothing
# pending. A known flake is re-run once (exit 17), the next red on that head goes to repair as a
# fix-first verdict (exit 16); pending checks, a conflict and a merge keep their old exits.
# Stubbed gh, pr-ready.sh and job-log.sh; the real failure-triage.sh, review-ledger.sh and hold.sh.
# Run: bats scripts/pr-merge-red.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  FX="$BATS_TEST_TMPDIR/fx" STUBS="$BATS_TEST_TMPDIR/stubs"
  mkdir -p "$FX/logs/555/1" "$BATS_TEST_TMPDIR/bin" "$STUBS"
  export FX PATH="$BATS_TEST_TMPDIR/bin:$PATH" ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state"
  export ORCHESTRATE_SCRIPTS_DIR="$STUBS" ORCHESTRATE_AUTHOR=me ORCHESTRATE_NOW=1790510400 ORCHESTRATE_READ_SLEEP=0
  unset ORCHESTRATE_DIRECT_MERGE ORCHESTRATE_MERGE_SENSITIVE ORCHESTRATE_FAST_PATH_OVER ORCHESTRATE_ADMIN_MERGE \
    ORCHESTRATE_REVIEW_BOT_LOGIN ORCHESTRATE_REVIEW_TRIGGER ORCHESTRATE_REVIEW_CHECK ORCHESTRATE_REVIEW_POST
  STATE="$ORCHESTRATE_STATE_DIR/o__r"
  HEAD=abcdef0123456789abcdef0123456789abcdef01
  echo "sim failed: timeout" >"$FX/logs/555/1/9.log"
  # $FX/row: pr-ready.sh's row; $FX/joblog-rc: job-log.sh's exit; $FX/class: the classifier's verdict.
  printf '1\tBLOCK\tabcdef012\tMERGEABLE\t1\tfail:sim\n' >"$FX/row"
  echo known-flake >"$FX/class"
  cat >"$STUBS/pr-ready.sh" <<'STUB'
#!/usr/bin/env bash
cat "$FX/row"
STUB
  cat >"$STUBS/job-log.sh" <<'STUB'
#!/usr/bin/env bash
echo "job-log $*" >>"$FX/calls"
rc=$(cat "$FX/joblog-rc" 2>/dev/null || echo 0)
if [ "$rc" = 0 ]; then echo "available $FX/logs/555/1/9.log 20"; else echo not-yet-available; fi
exit "$rc"
STUB
  cat >"$BATS_TEST_TMPDIR/classify" <<'STUB'
#!/usr/bin/env bash
echo "classify $*" >>"$FX/calls"
echo "$(cat "$FX/class") from the stub"
STUB
  cat >"$BATS_TEST_TMPDIR/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$FX/calls"
HEAD=abcdef0123456789abcdef0123456789abcdef01
case "$*" in
  "api repos/o/r") echo '{"default_branch":"main"}' ;;
  "api repos/o/r/pulls/1 "*) echo main ;;
  "run rerun"*) [ ! -f "$FX/rerun-fail" ] || { echo "HTTP 403" >&2; exit 1; } ;;
  "pr merge"*) echo MERGED >"$FX/merged" ;;
  "pr view"*) if [ -f "$FX/merged" ]; then echo '{"state":"MERGED","mergeCommit":{"oid":"feedface"}}'
    else jq -n --arg h "$HEAD" '{state: "OPEN", isDraft: false, isCrossRepository: false, headRefOid: $h,
      author: {login: "me"}, mergeable: "MERGEABLE", autoMergeRequest: null, labels: []}'; fi ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
STUB
  chmod +x "$STUBS/pr-ready.sh" "$STUBS/job-log.sh" "$BATS_TEST_TMPDIR/classify" "$BATS_TEST_TMPDIR/bin/gh"
  touch "$FX/calls"
}

pm() { run "$SCRIPTS/pr-merge.sh" --repo o/r --pr 1 --head abcdef0 "$@"; }
red() { pm --route-red --classifier "$BATS_TEST_TMPDIR/classify"; }
count() { grep -c -- "$1" "$FX/calls" || true; }
latest() { "$SCRIPTS/review-ledger.sh" latest --repo o/r --pr 1 | cut -f3; }

@test "red with nothing pending: a known flake is re-run once (17), the next red goes to repair (16), then held (14)" {
  red
  [ "$status" -eq 17 ]
  [ "$output" = "rerun: PR 1 is red with nothing pending; re-ran sim once (failure-triage.sh); poll again" ]
  [ "$(count '^run rerun 555 --failed --repo o/r')" -eq 1 ]
  grep -q "classify --repo o/r --run 555" "$FX/calls"
  grep -q $'\tcheck=sim\trun=555\trerun-requested' "$STATE/pr-reruns.tsv"
  grep -q $'\tred: re-run once: sim' "$STATE/merges.log"
  # The rerun failed the same way: repair, not a second rerun.
  red
  [ "$status" -eq 16 ]
  [[ "$output" == "red: PR 1 is red with nothing pending (sim: reproduce second-failure verdict=known-flake rerun=555); fix-first recorded for abcdef012: shepherd.sh pass routes the repair" ]]
  [ "$(count '^run rerun')" -eq 1 ]
  [ "$(latest)" = fix-first ]
  grep -q $'\t1\tfix-first\t'"$HEAD"$'\tred: sim: reproduce second-failure' "$STATE/reviews.tsv"
  grep -q '^1 until:review-ship ' "$STATE/holds"
  # The loop's next poll is refused as held, and nothing is routed twice.
  red
  [ "$status" -eq 14 ]
  [ "$(count '^pr merge')" -eq 0 ]
}

@test "a failure the classifier places goes to repair at once, with nothing re-run" {
  echo test-failure >"$FX/class"
  red
  [ "$status" -eq 16 ]
  [[ "$output" == *"(sim: triage classified verdict=test-failure)"* ]]
  [ "$(count '^run rerun')" -eq 0 ]
  [ "$(latest)" = fix-first ]
}

@test "two red checks: one needing repair sends the PR to repair and re-runs neither" {
  printf '1\tBLOCK\tabcdef012\tMERGEABLE\t1\tfail:sim,lint threads=1\n' >"$FX/row"
  cat >"$BATS_TEST_TMPDIR/classify" <<'STUB'
#!/usr/bin/env bash
n=$(grep -c '^classify' "$FX/calls"); echo "classify $*" >>"$FX/calls"
if [ "$n" = 0 ]; then echo flake; else echo lint-error; fi
STUB
  red
  [ "$status" -eq 16 ]
  [[ "$output" == *"(lint: triage classified verdict=lint-error)"* ]]
  [ "$(count '^run rerun')" -eq 0 ]
}

@test "pending checks still wait (exit 7), with or without a failure beside them; nothing is routed" {
  printf '1\tWAIT\tabcdef012\tMERGEABLE\t1\tpending:sim\n' >"$FX/row"
  red
  [ "$status" -eq 7 ]
  [ "$output" = "not ready: WAIT pending:sim" ]
  printf '1\tBLOCK\tabcdef012\tMERGEABLE\t1\tfail:lint pending:sim\n' >"$FX/row"
  red
  [ "$status" -eq 7 ]
  [ "$output" = "not ready: BLOCK fail:lint pending:sim" ]
  [ "$(count '^job-log')" -eq 0 ]
  [ ! -f "$STATE/reviews.tsv" ]
}

@test "a conflict keeps exit 7 even when red, and red without --route-red is exit 7 as before" {
  printf '1\tBLOCK\tabcdef012\tCONFLICTING\t1\tconflict fail:sim\n' >"$FX/row"
  red
  [ "$status" -eq 7 ]
  [ "$output" = "not ready: BLOCK conflict fail:sim" ]
  printf '1\tBLOCK\tabcdef012\tMERGEABLE\t1\tfail:sim\n' >"$FX/row"
  pm
  [ "$status" -eq 7 ]
  [ "$output" = "not ready: BLOCK fail:sim" ]
  [ "$(count '^job-log')" -eq 0 ]
  [ "$(count '^run rerun')" -eq 0 ]
  [ ! -f "$STATE/reviews.tsv" ]
}

@test "a READY row still merges with --route-red (exit 0)" {
  printf '1\tREADY\tabcdef012\tMERGEABLE\t1\t-\n' >"$FX/row"
  red
  [ "$status" -eq 0 ]
  [ "$(count '^pr merge 1 --repo o/r --squash --match-head-commit')" -eq 1 ]
  [ "$(count '^job-log')" -eq 0 ]
}

@test "a log not available yet is exit 9, nothing attempted; a refused rerun goes to repair" {
  echo 11 >"$FX/joblog-rc"
  red
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: PR 1 is red (sim) and its log is not available yet; nothing was attempted" ]
  [ ! -f "$STATE/reviews.tsv" ]
  rm "$FX/joblog-rc"
  touch "$FX/rerun-fail"
  red
  [ "$status" -eq 16 ]
  [[ "$output" == *"(sim: failed: gh run rerun 555: HTTP 403)"* ]]
  [ "$(latest)" = fix-first ]
}
