#!/usr/bin/env bats
# pr-merge.sh --route-red (#666): a per-PR merge loop stops polling a PR that is red with nothing
# pending. A known flake is re-run once (exit 17), the next red on that head goes to repair as a
# fix-first verdict (exit 16); pending checks, a conflict and a merge keep their old exits. Only a
# head a ship verdict covers is routed. Stubbed gh, pr-ready.sh and job-log.sh; the real
# failure-triage.sh, review-ledger.sh and hold.sh. The fake gh refuses a second rerun of a run that
# is in progress, as GitHub does.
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
  # $FX/row: pr-ready.sh's row; $FX/joblog-rc: job-log.sh's exit; $FX/class: the classifier's verdict;
  # $FX/log-<check>: that check's log path (default run 555's job 9); $FX/live-head: the PR's head
  # (default HEAD); $FX/running-<run>: run <run> was re-run and is in progress.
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
c=""; while [ $# -gt 0 ]; do [ "$1" = --check ] && c=$2; shift; done
lp=$(cat "$FX/log-$c" 2>/dev/null || echo "$FX/logs/555/1/9.log")
if [ "$rc" = 0 ]; then echo "available $lp 20"; else echo "not-yet-available-or-worse $rc"; fi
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
  "run rerun"*) [ ! -f "$FX/rerun-fail" ] || { echo "HTTP 403" >&2; exit 1; }
    id=${3%% *}; [ ! -f "$FX/running-$id" ] || { echo "run $id cannot be rerun; it is already running (HTTP 403)" >&2; exit 1; }
    touch "$FX/running-$id" ;;
  "pr merge"*) echo MERGED >"$FX/merged" ;;
  "pr view"*) if [ -f "$FX/view-fail" ]; then echo "HTTP 502" >&2; exit 1
    elif [ -f "$FX/merged" ]; then echo '{"state":"MERGED","mergeCommit":{"oid":"feedface"}}'
    else h=$(cat "$FX/live-head" 2>/dev/null || echo "$HEAD"); jq -n --arg h "$h" '{state: "OPEN", isDraft: false, isCrossRepository: false, headRefOid: $h,
      author: {login: "me"}, mergeable: "MERGEABLE", autoMergeRequest: null, labels: []}'; fi ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
STUB
  chmod +x "$STUBS/pr-ready.sh" "$STUBS/job-log.sh" "$BATS_TEST_TMPDIR/classify" "$BATS_TEST_TMPDIR/bin/gh"
  touch "$FX/calls"
  # The head was reviewed: ship at HEAD. Tests of an unreviewed head remove it.
  "$SCRIPTS/review-ledger.sh" record --repo o/r --pr 1 --verdict ship --head "$HEAD" >/dev/null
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
  [ "$(latest)" = ship ]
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
  [ "$(latest)" = ship ]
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
  [ "$(latest)" = ship ]
  rm "$FX/joblog-rc"
  touch "$FX/rerun-fail"
  red
  [ "$status" -eq 16 ]
  [[ "$output" == *"(sim: failed: gh run rerun 555: HTTP 403)"* ]]
  [ "$(latest)" = fix-first ]
}

@test "two flaky checks of one workflow run: the run is re-run once, both are logged, both repair next" {
  printf '1\tBLOCK\tabcdef012\tMERGEABLE\t1\tfail:sim,lint\n' >"$FX/row"
  red
  [ "$status" -eq 17 ]
  [ "$output" = "rerun: PR 1 is red with nothing pending; re-ran sim lint once (failure-triage.sh); poll again" ]
  [ "$(count '^run rerun 555 ')" -eq 1 ]
  grep -q $'\tcheck=sim\trun=555\trerun-requested$' "$STATE/pr-reruns.tsv"
  grep -q $'\tcheck=lint\trun=555\trerun-requested with sim (pr-merge.sh --route-red)$' "$STATE/pr-reruns.tsv"
  # Both fail again: a second failure each, no second rerun (the fake gh would refuse it).
  red
  [ "$status" -eq 16 ]
  [[ "$output" == *"(sim: reproduce second-failure verdict=known-flake rerun=555; lint: reproduce second-failure verdict=known-flake rerun=555)"* ]]
  [ "$(count '^run rerun')" -eq 1 ]
}

@test "one run with a rerun and a rerun-full check is re-run once, in full" {
  printf '1\tBLOCK\tabcdef012\tMERGEABLE\t1\tfail:sim,lint\n' >"$FX/row"
  echo "Error: needs.build.result is skipped" >"$FX/logs/555/1/10.log"
  echo "$FX/logs/555/1/10.log" >"$FX/log-lint"
  red
  [ "$status" -eq 17 ]
  [ "$(count '^run rerun 555 --repo o/r')" -eq 1 ]
  [ "$(count '^run rerun')" -eq 1 ]
  grep -q $'\tcheck=lint\trun=555\tfull-rerun-requested$' "$STATE/pr-reruns.tsv"
  grep -q $'\tcheck=sim\trun=555\tfull-rerun-requested with lint (pr-merge.sh --route-red)$' "$STATE/pr-reruns.tsv"
}

@test "a check whose job runs again is pending: exit 7, nothing recorded or re-run" {
  echo 10 >"$FX/joblog-rc"
  red
  [ "$status" -eq 7 ]
  [ "$output" = "not ready: BLOCK fail:sim" ]
  [ "$(count '^run rerun')" -eq 0 ]
  [ "$(latest)" = ship ]
  grep -q $'\tred: sim is running again; pending' "$STATE/merges.log"
}

@test "a log that can never be read (job-log.sh exit 12, 13, 15) goes to repair with a red: note naming the check" {
  local rc why
  for rc in 12 13 15; do
    case "$rc" in 12) why="its log expired" ;; 13) why="its log is forbidden" ;; *) why="no Actions run to read" ;; esac
    "$SCRIPTS/review-ledger.sh" record --repo o/r --pr 1 --verdict ship --head "$HEAD" >/dev/null
    echo "$rc" >"$FX/joblog-rc"
    red
    [ "$status" -eq 16 ]
    [[ "$output" == *"(sim: $why (job-log.sh exit $rc))"* ]]
    [ "$(latest)" = fix-first ]
    grep -q "red: sim: $why (job-log.sh exit $rc)" "$STATE/reviews.tsv"
  done
  [ "$(count '^classify')" -eq 0 ]
  [ "$(count '^run rerun')" -eq 0 ]
}

@test "an unreadable log beside a flaky one: nothing is re-run, both go to repair" {
  printf '1\tBLOCK\tabcdef012\tMERGEABLE\t1\tfail:sim,lint\n' >"$FX/row"
  echo 15 >"$FX/joblog-rc"
  red
  [ "$status" -eq 16 ]
  [[ "$output" == *"(sim: no Actions run to read (job-log.sh exit 15); lint: no Actions run to read (job-log.sh exit 15))"* ]]
  [ "$(count '^run rerun')" -eq 0 ]
}

@test "a failed log read (job-log.sh exit 2) is still unverified: exit 9, nothing recorded" {
  echo 2 >"$FX/joblog-rc"
  red
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: PR 1 is red (sim) and its log cannot be read (job-log.sh exit 2: not-yet-available-or-worse 2); nothing was attempted" ]
  [ "$(latest)" = ship ]
}

@test "an unreviewed red head, or one whose ship has no head, is exit 7 and never marked reviewed" {
  rm "$STATE/reviews.tsv"
  red
  [ "$status" -eq 7 ]
  [ "$output" = "not ready: BLOCK fail:sim" ]
  [ "$(count '^job-log')" -eq 0 ]
  [ ! -f "$STATE/reviews.tsv" ]
  "$SCRIPTS/review-ledger.sh" record --repo o/r --pr 1 --verdict ship >/dev/null
  red
  [ "$status" -eq 7 ]
  [ "$(count '^job-log')" -eq 0 ]
  [ "$(latest)" = ship ]
  grep -q $'\tred: not routed: no ship verdict covers abcdef012' "$STATE/merges.log"
}

@test "a head that moves while the checks are judged: exit 9, no fix-first recorded" {
  echo test-failure >"$FX/class"
  cat >"$BATS_TEST_TMPDIR/classify" <<'STUB'
#!/usr/bin/env bash
echo "classify $*" >>"$FX/calls"
echo 1234567890123456789012345678901234567890 >"$FX/live-head"
echo test-failure
STUB
  red
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: PR 1 head moved from abcdef012 to 123456789 while it was judged red; nothing was recorded" ]
  [ "$(latest)" = ship ]
}

# A stand-in for one of the real scripts: it answers what $FX files say and passes the rest on.
stub_triage() {
  export REAL_SCRIPTS="$SCRIPTS"
  cat >"$STUBS/failure-triage.sh" <<'STUB'
#!/usr/bin/env bash
if [ "$1" = rerun ] && [ -f "$FX/ft-rerun-rc" ]; then cat "$FX/ft-rerun-out"; exit "$(cat "$FX/ft-rerun-rc")"; fi
if [ "$1" = decide ] && [ -f "$FX/ft-decide" ]; then cat "$FX/ft-decide"; exit 0; fi
exec "$REAL_SCRIPTS/failure-triage.sh" "$@"
STUB
  chmod +x "$STUBS/failure-triage.sh"
}
stub_ledger() {
  export REAL_SCRIPTS="$SCRIPTS"
  cat >"$STUBS/review-ledger.sh" <<'STUB'
#!/usr/bin/env bash
if [ "$1" = latest ] && [ -f "$FX/ledger-latest-rc" ]; then
  echo x >>"$FX/latest-calls"; n=$(grep -c x "$FX/latest-calls")
  [ "$n" -lt "$(cat "$FX/ledger-latest-from")" ] || exit "$(cat "$FX/ledger-latest-rc")"
fi
if [ "$1" = record ] && [ -f "$FX/ledger-record-rc" ]; then echo "disk full"; exit "$(cat "$FX/ledger-record-rc")"; fi
exec "$REAL_SCRIPTS/review-ledger.sh" "$@"
STUB
  chmod +x "$STUBS/review-ledger.sh"
}

@test "an unreadable review ledger when routing is exit 9: nothing is routed" {
  stub_ledger
  # The hold gate reads the ledger twice and gets its row; the third read, the router's, fails.
  echo 4 >"$FX/ledger-latest-rc"
  echo 3 >"$FX/ledger-latest-from"
  red
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: the review ledger could not be read (review-ledger.sh latest); nothing was attempted" ]
  [ "$(count '^job-log')" -eq 0 ]
  grep -q $'\trefused: review ledger unreadable' "$STATE/merges.log"
}

@test "a ship recorded at another name of this head covers it: the red is routed (a flake re-run)" {
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null GIT_CONFIG_NOSYSTEM=1
  g="$BATS_TEST_TMPDIR/g"
  git init -q "$g"
  git -C "$g" -c user.name=t -c user.email=t@t.invalid commit -q --allow-empty -m one
  sha=$(git -C "$g" rev-parse HEAD)
  git -C "$g" tag reviewed
  git -C "$g" update-ref refs/remotes/origin/main "$sha"
  export ORCHESTRATE_GIT_DIR="$g"
  echo "$sha" >"$FX/live-head"
  printf '1\tBLOCK\t%s\tMERGEABLE\t1\tfail:sim\n' "${sha:0:9}" >"$FX/row"
  rm "$STATE/reviews.tsv"
  "$SCRIPTS/review-ledger.sh" record --repo o/r --pr 1 --verdict ship --head reviewed >/dev/null
  run "$SCRIPTS/pr-merge.sh" --repo o/r --pr 1 --head "${sha:0:7}" --route-red --classifier "$BATS_TEST_TMPDIR/classify"
  [ "$status" -eq 17 ]
  [ "$(count '^run rerun 555 ')" -eq 1 ]
}

@test "a failing check with no run id in its log path is repaired, never re-run" {
  stub_triage
  mkdir -p "$FX/logs/x"
  echo "sim failed: timeout" >"$FX/logs/x/9.log"
  echo "$FX/logs/x/9.log" >"$FX/log-sim"
  echo "rerun flake from the stub" >"$FX/ft-decide"
  red
  [ "$status" -eq 16 ]
  [[ "$output" == *"(sim: rerun flake from the stub (no run to re-run))"* ]]
  [ "$(count '^run rerun')" -eq 0 ]
  [ "$(count '^classify')" -eq 0 ]
  [ "$(latest)" = fix-first ]
}

@test "failure-triage.sh decide giving no answer is exit 9, nothing attempted" {
  stub_triage
  : >"$FX/ft-decide"
  red
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: PR 1 is red (sim) and failure-triage.sh decide gave no answer; nothing was attempted" ]
  [ "$(count '^run rerun')" -eq 0 ]
  [ "$(latest)" = ship ]
  grep -q $'\tred: failure-triage.sh decide gave no answer for sim: none' "$STATE/merges.log"
}

@test "a rerun refused because the head moved (4) is exit 3, with its message" {
  stub_triage
  echo "stale: PR 1 head moved" >"$FX/ft-rerun-out"
  echo 4 >"$FX/ft-rerun-rc"
  red
  [ "$status" -eq 3 ]
  [ "$output" = "stale: PR 1 head moved" ]
  [ "$(latest)" = ship ]
  grep -q $'\trefused: head moved during --route-red' "$STATE/merges.log"
}

@test "a rerun that failure-triage.sh could not verify (9) is exit 9 and nothing is recorded" {
  stub_triage
  echo "unverified: the rerun log could not be written" >"$FX/ft-rerun-out"
  echo 9 >"$FX/ft-rerun-rc"
  red
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: the rerun log could not be written; PR 1 is red" ]
  [ "$(latest)" = ship ]
}

@test "a rerun log that cannot be written for the run's other check is exit 9" {
  stub_triage
  printf '1\tBLOCK\tabcdef012\tMERGEABLE\t1\tfail:sim,lint\n' >"$FX/row"
  echo ok >"$FX/ft-rerun-out"
  echo 0 >"$FX/ft-rerun-rc"
  mkdir -p "$STATE/pr-reruns.tsv"
  red
  [ "$status" -eq 9 ]
  [[ "$output" == *"run 555 of PR 1 was re-run but pr-reruns.tsv could not be written for lint" ]]
  [ "$(latest)" = ship ]
}

@test "a head that cannot be read again after the checks were judged: exit 9, no fix-first" {
  echo test-failure >"$FX/class"
  cat >"$BATS_TEST_TMPDIR/classify" <<'STUB'
#!/usr/bin/env bash
touch "$FX/view-fail"
echo test-failure
STUB
  red
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: PR 1 is red (sim: triage classified verdict=test-failure) and its head could not be read again; nothing was recorded" ]
  [ "$(latest)" = ship ]
}

@test "a repair the ledger cannot record is exit 9 and says why" {
  stub_ledger
  echo test-failure >"$FX/class"
  echo 5 >"$FX/ledger-record-rc"
  red
  [ "$status" -eq 9 ]
  [[ "$output" == "unverified: PR 1 is red (sim: triage classified verdict=test-failure) and its repair could not be recorded (review-ledger.sh exit 5: disk full)" ]]
  [ "$(latest)" = ship ]
  grep -q $'\tred: repair not recorded (review-ledger.sh exit 5)' "$STATE/merges.log"
}
