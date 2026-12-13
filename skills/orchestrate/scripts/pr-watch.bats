#!/usr/bin/env bats
# pr-watch.sh (#636): a local orchestrator wakes on PR events (`gh event listen --follow`) instead
# of polling ticks. gh is stubbed: each stream is a script that changes the PR's fixtures, emits an
# event line and waits until the watch has re-read the PR, so every event is judged against the
# state it announced. Covers the change lines, repeated events, the --cap and missing-gh fallbacks,
# a dropped stream, one watch per repo, and the mode report.
bats_require_minimum_version 1.5.0

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  export ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state" PR_WATCH_FAKE_SLEEP=1 ORCHESTRATE_AUTHOR=me
  stub_gh_routes
  for n in 5 6; do
    pr "$n" open aaaaaaaa clean
    echo '[]' >"$FX/reviews-$n.json"
    gh_route "api repos/o/r/pulls/$n" "pr-$n.json"
    gh_route "api repos/o/r/pulls/$n/reviews*" "reviews-$n.json"
  done
  checks pending
  gh_route "api repos/o/r/commits/*/check-runs*" checks.json
  gh_routes <<'R'
case "$a" in
  "event listen --help") [ -f "$FX/no-event" ] && exit 1; exit 0 ;;
  "event listen --repo o/r --pr "*" --follow")
    n=${a#*--pr }; n=${n%% *}
    # reads K: wait until the watch has read PR n's reviews K times (the last read of a reading).
    reads() { local i=0; until [ "$(grep -c "pulls/$n/reviews" "$FX/calls")" -ge "$1" ]; do
      i=$((i + 1)); [ "$i" -lt 400 ] || exit 7; sleep 0.05; done; }
    [ -f "$FX/stream-$n.sh" ] && . "$FX/stream-$n.sh"
    exit 0 ;;
esac
R
  mkdir -p "$BATS_TEST_TMPDIR/scripts"
  printf '#!/bin/sh\necho "pr-ready $*" >>"%s/pr-ready-calls"\nprintf "5\\tREADY\\tabc\\tMERGEABLE\\t3\\t-\\n"\n' \
    "$BATS_TEST_TMPDIR" >"$BATS_TEST_TMPDIR/scripts/pr-ready.sh"
  chmod +x "$BATS_TEST_TMPDIR/scripts/pr-ready.sh"
  export ORCHESTRATE_SCRIPTS_DIR="$BATS_TEST_TMPDIR/scripts"
  SD="$ORCHESTRATE_STATE_DIR/o__r"
}

teardown() {
  [ -z "${LIVE:-}" ] || kill "$LIVE" 2>/dev/null || true
}

# pr N STATE HEAD MERGEABLE_STATE [merged]
pr() {
  printf '{"number":%s,"state":"%s","merged":%s,"head":{"sha":"%s"},"mergeable_state":"%s"}\n' \
    "$1" "$2" "${5:-false}" "$3" "$4" >"$FX/pr-$1.json"
}
# checks pending|pass|fail
checks() {
  case "$1" in
    pending) echo '{"check_runs":[{"name":"test","status":"in_progress","conclusion":null}]}' ;;
    pass) echo '{"check_runs":[{"name":"test","status":"completed","conclusion":"success"},{"name":"lint","status":"completed","conclusion":"skipped"}]}' ;;
    fail) echo '{"check_runs":[{"name":"unit tests","status":"completed","conclusion":"failure"},{"name":"lint","status":"completed","conclusion":"success"}]}' ;;
  esac >"$FX/checks.json"
}
# stream N <<'S' ... S: the event stream of PR N; inside it, fixtures change, `reads K` waits.
stream() { cat >"$FX/stream-$1.sh"; }

@test "each event re-reads the PR and prints only what changed; a repeated event prints nothing" {
  stream 5 <<'S'
reads 1
. "$FX/helpers"; checks pass; echo '{"event":"check_suite.status.changed"}'; reads 2
echo '{"event":"check_suite.status.changed"}'; reads 3
echo '[{"state":"COMMENTED"}]' >"$FX/reviews-5.json"; echo '{"event":"review.submitted"}'; reads 4
pr 5 open bbbbbbbbbb clean; checks pending; echo '{"event":"head.changed"}'; reads 5
checks fail; echo '{"event":"check_suite.status.changed"}'; reads 6
pr 5 open bbbbbbbbbb dirty; echo '{"event":"merge_conflict"}'; reads 7
pr 5 closed bbbbbbbbbb dirty true; echo '{"event":"state.changed"}'
S
  declare -f pr checks >"$FX/helpers"
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5
  [ "$status" -eq 0 ]
  [ "$output" = "o/r#5 checks-done pass
o/r#5 review count=1
o/r#5 pushed head=bbbbbbb
o/r#5 checks-done fail:unit_tests
o/r#5 conflict
o/r#5 merged" ]
  [ -z "$stderr" ]
  [ ! -e "$SD/pr-watch.armed" ]
  [ ! -e "$BATS_TEST_TMPDIR/pr-ready-calls" ]
}

@test "two PRs: one stream each, each ends when its PR leaves the open state" {
  declare -f pr checks >"$FX/helpers"
  stream 5 <<'S'
reads 1
. "$FX/helpers"; pr 5 closed aaaaaaaa clean true; echo merged-event
S
  stream 6 <<'S'
reads 1
. "$FX/helpers"; pr 6 closed aaaaaaaa clean; echo closed-event
S
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5,6
  [ "$status" -eq 0 ]
  [[ "$output" == *"o/r#5 merged"* ]]
  [[ "$output" == *"o/r#6 closed"* ]]
  [ "${#lines[@]}" -eq 2 ]
  [ "$(grep -c '^event listen --repo o/r --pr' "$FX/calls")" -eq 2 ]
}

@test "a PR already merged at the start ends its stream with no subscription" {
  pr 5 closed aaaaaaaa clean true
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5
  [ "$status" -eq 0 ]
  [ "$output" = "o/r#5 merged" ]
  ! grep -q '^event listen --repo' "$FX/calls"
}

@test "a stream that drops while the PR is open falls back to the bounded pr-ready.sh --delta poll" {
  stream 5 <<'S'
reads 1
echo '{"event":"check_suite.status.changed"}'; reads 2
S
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5 --poll 30 --polls 2
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"pr-watch: fallback=poll reason=stream-dropped pr=5 last-event={\"event\":\"check_suite.status.changed\"}"* ]]
  [[ "$stderr" == *"pr-watch: wait 30"* ]]
  [[ "$stderr" == *"bound reached (2 passes)"* ]]
  [ "$output" = "o/r#5 poll READY -
o/r#5 poll READY -" ]
  [ "$(cat "$BATS_TEST_TMPDIR/pr-ready-calls")" = "pr-ready --repo o/r --delta
pr-ready --repo o/r --delta" ]
}

@test "gh with no 'event listen' falls back to the poll and says so" {
  touch "$FX/no-event"
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5 --polls 1
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"pr-watch: fallback=poll reason=no-gh-event"* ]]
  [[ "$stderr" != *"pr-watch: wait"* ]]
  [ "$output" = "o/r#5 poll READY -" ]
  ! grep -q '^event listen --repo' "$FX/calls"
}

@test "more open PRs than --cap: no subscription, the poll instead" {
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5,6,7 --cap 2 --polls 1
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"pr-watch: fallback=poll reason=cap (3 PRs > --cap 2)"* ]]
  ! grep -q '^event listen --repo' "$FX/calls"
}

@test "--mine watches the open PRs of ORCHESTRATE_AUTHOR only" {
  echo '[{"number":5,"user":{"login":"me"}},{"number":6,"user":{"login":"else"}}]' >"$FX/open.json"
  gh_route "api repos/o/r/pulls?state=open&per_page=100" open.json
  pr 5 closed aaaaaaaa clean true
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --mine
  [ "$status" -eq 0 ]
  [ "$output" = "o/r#5 merged" ]
  ! grep -q 'pulls/6' "$FX/calls"
}

@test "--mine with no open PR of mine exits 0 and says so; an unreadable list is exit 4" {
  echo '[]' >"$FX/open.json"
  gh_route "api repos/o/r/pulls?state=open&per_page=100" open.json
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --mine
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"no open PR to watch"* ]]
  : >"$FX/routes.tsv"
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --mine
  [ "$status" -eq 4 ]
}

@test "one watch per repo: a live armed watch refuses a second (exit 3); a dead one's file is taken over" {
  sleep 30 &
  LIVE=$!
  mkdir -p "$SD"
  echo "pid=$LIVE host=${HOSTNAME:-$(uname -n)} since=1 mode=events prs=5" >"$SD/pr-watch.armed"
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"already armed for o/r"* ]]
  kill "$LIVE"; wait "$LIVE" 2>/dev/null || true
  pr 5 closed aaaaaaaa clean true
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5
  [ "$status" -eq 0 ]
  [ ! -e "$SD/pr-watch.armed" ]
}

@test "mode: traveling, local-event, polling (fallback, dead, none) per repository" {
  sleep 30 &
  LIVE=$!
  h=${HOSTNAME:-$(uname -n)}
  mkdir -p "$ORCHESTRATE_STATE_DIR"/{a__t,b__e,c__f,d__d,e__p}
  echo 2026-12-10T00:00:00Z >"$ORCHESTRATE_STATE_DIR/a__t/TRAVELING"
  echo "pid=$LIVE host=$h since=1 mode=events prs=5,6" >"$ORCHESTRATE_STATE_DIR/b__e/pr-watch.armed"
  echo "pid=$LIVE host=$h since=1 mode=poll prs=5 reason=cap" >"$ORCHESTRATE_STATE_DIR/c__f/pr-watch.armed"
  echo "pid=999999999 host=$h since=1 mode=events prs=5" >"$ORCHESTRATE_STATE_DIR/d__d/pr-watch.armed"
  run --separate-stderr "$SCRIPTS/pr-watch.sh" mode
  [ "$status" -eq 0 ]
  [ "$output" = "mode a/t traveling since=2026-12-10T00:00:00Z
mode b/e local-event prs=5,6
mode c/f polling pr-watch=fallback:cap
mode d/d polling pr-watch=dead
mode e/p polling" ]
  run --separate-stderr "$SCRIPTS/pr-watch.sh" mode --repo b/e
  [ "$output" = "mode b/e local-event prs=5,6" ]
  [ ! -s "$FX/calls" ]
  export ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/empty"
  run --separate-stderr "$SCRIPTS/pr-watch.sh" mode
  [ "$output" = "modes none" ]
}

@test "usage: watch needs one repo and PRs; bad numbers and mode flags are refused with exit 2" {
  for args in "watch --prs 5" "watch --repo o/r" "watch --repo o/r --prs 5,x" "watch --repo o/r --prs 5 --mine" \
    "watch --repo bad --prs 5" "watch --repo o/r --prs 5 --cap 0" "watch --repo o/r --prs 5 --poll x" \
    "mode --prs 5" "watch --repo o/r --prs" "nope" ""; do
    # shellcheck disable=SC2086 # split on purpose
    run --separate-stderr "$SCRIPTS/pr-watch.sh" $args
    [ "$status" -eq 2 ] || { echo "args: $args -> $status"; false; }
  done
  [ ! -s "$FX/calls" ]
  [ ! -e "$ORCHESTRATE_STATE_DIR" ]
}
