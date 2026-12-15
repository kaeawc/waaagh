#!/usr/bin/env bats
# pr-watch.sh (#636): a local orchestrator wakes on PR events (`gh event listen --follow`) instead
# of polling ticks. gh is stubbed: `event listen` takes only the flags gh 2.107's help lists and
# refuses any other as real gh does (`unknown flag: --repo`, usage on stderr, exit 1). Each stream is
# a script that changes the PR's fixtures, prints an attach status line on stderr (`attached`) or an
# event through the caller's --jq (`ev TYPE`), and waits until the watch has re-read the PR, so
# every event is judged against the state it announced. Covers the change lines, repeated events,
# re-reads on attach and reconnect, statuses, the --cap, missing-gh, refused-flag, auth and timeout
# fallbacks, a dropped stream, one watch per repo, and the mode report.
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
  status none
  gh_route "api repos/o/r/commits/*/check-runs?per_page=100" checks.json
  gh_route "api repos/o/r/commits/*/status?per_page=100" status.json
  gh_routes <<'R'
case "$a" in
  "event listen --help") [ -f "$FX/no-event" ] && exit 1; exit 0 ;;
  "event listen "*)
    [ ! -f "$FX/no-listen" ] || { printf 'unknown command "listen" for "gh event"\n\nUsage:  gh event <command> [flags]\n' >&2; exit 1; }
    shift 2
    url="" jqx=. follow=no
    while [ $# -gt 0 ]; do
      case "$1" in
        --follow) follow=yes; shift ;;
        --count | --event | --jq | -q | --resource | --subscription | --template | -t | --timeout)
          [ $# -ge 2 ] || { echo "flag needs an argument: $1" >&2; exit 1; }
          [ "$1" != --resource ] || url=$2
          [ "$1" != --jq ] || jqx=$2
          shift 2 ;;
        *) printf 'unknown flag: %s\n\nUsage:  gh event listen [flags]\n\nFlags:\n  --resource string\n' "$1" >&2; exit 1 ;;
      esac
    done
    [ "$follow" = yes ] || exit 7
    n=${url#https://github.com/o/r/pull/}
    [ "$n" != "$url" ] || exit 7
    # reads K: wait until the watch has read PR n's reviews K times (the last read of a reading).
    reads() { local i=0; until [ "$(grep -c "pulls/$n/reviews" "$FX/calls")" -ge "$1" ]; do
      i=$((i + 1)); [ "$i" -lt 400 ] || exit 7; sleep 0.05; done; }
    attached() { echo "Listening for events on $url" >&2; }
    ev() { printf '{"type":"com.github.pull_request.%s.v1","data":{}}\n' "$1" | jq -r "$jqx"; }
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
# status STATE: one commit status, context ci/legacy, in STATE; none: no status
status() {
  case "$1" in
    none) echo '{"state":"pending","statuses":[]}' ;;
    *) printf '{"state":"%s","statuses":[{"context":"ci/legacy","state":"%s"}]}\n' "$1" "$1" ;;
  esac >"$FX/status.json"
}
# stream N <<'S' ... S: the event stream of PR N; inside it, fixtures change, `reads K` waits.
stream() { cat >"$FX/stream-$1.sh"; }

@test "each event re-reads the PR and prints only what changed; a repeated event prints nothing" {
  stream 5 <<'S'
attached; reads 2
. "$FX/helpers"; checks pass; ev check_suite.status.changed; reads 3
ev check_suite.status.changed; reads 4
echo '[{"state":"COMMENTED"}]' >"$FX/reviews-5.json"; ev review.submitted; reads 5
pr 5 open bbbbbbbbbb clean; checks pending; ev head.changed; reads 6
checks fail; ev check_suite.status.changed; reads 7
pr 5 open bbbbbbbbbb dirty; ev merge_conflict; reads 8
pr 5 closed bbbbbbbbbb dirty true; ev state.changed
S
  declare -f pr checks status >"$FX/helpers"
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

@test "the stream is gh's real call: --resource URL, --follow, the five event types, a 24h --timeout" {
  declare -f pr checks status >"$FX/helpers"
  stream 6 <<'S'
attached; reads 2
. "$FX/helpers"; pr 6 closed aaaaaaaa clean; ev state.changed
S
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 6
  [ "$status" -eq 0 ]
  [ "$output" = "o/r#6 closed" ]
  want='event listen --resource https://github.com/o/r/pull/6 --follow --event com.github.pull_request.check_suite.status.changed.v1,com.github.pull_request.state.changed.v1,com.github.pull_request.review.submitted.v1,com.github.pull_request.head.changed.v1,com.github.pull_request.merge_conflict.v1 --timeout 24h --jq "pr-watch-event " + (.type // "-")'
  [ "$(grep -c -F -x "$want" "$FX/calls")" -eq 1 ]
}

@test "the attach message and every reconnect re-read the PR: a change while detached is not lost" {
  stream 5 <<'S'
. "$FX/helpers"; checks pass; attached; reads 2
pr 5 open bbbbbbbbbb clean; checks fail; attached; reads 3
pr 5 closed bbbbbbbbbb clean true; ev state.changed
S
  declare -f pr checks status >"$FX/helpers"
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5
  [ "$status" -eq 0 ]
  [ "$output" = "o/r#5 checks-done pass
o/r#5 pushed head=bbbbbbb
o/r#5 checks-done fail:unit_tests
o/r#5 merged" ]
  [ -z "$stderr" ]
}

@test "commit statuses count with check runs: pending holds checks-done, a failed status fails it" {
  checks pass
  status pending
  stream 5 <<'S'
attached; reads 2
. "$FX/helpers"; status failure; ev check_suite.status.changed; reads 3
status success; ev check_suite.status.changed; reads 4
pr 5 closed aaaaaaaa clean true; ev state.changed
S
  declare -f pr checks status >"$FX/helpers"
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5
  [ "$status" -eq 0 ]
  [ "$output" = "o/r#5 checks-done fail:ci/legacy
o/r#5 checks-done pass
o/r#5 merged" ]
}

@test "two PRs: one stream each, each ends when its PR leaves the open state" {
  declare -f pr checks status >"$FX/helpers"
  stream 5 <<'S'
attached; reads 2
. "$FX/helpers"; pr 5 closed aaaaaaaa clean true; ev state.changed
S
  stream 6 <<'S'
attached; reads 2
. "$FX/helpers"; pr 6 closed aaaaaaaa clean; ev state.changed
S
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5,6
  [ "$status" -eq 0 ]
  [[ "$output" == *"o/r#5 merged"* ]]
  [[ "$output" == *"o/r#6 closed"* ]]
  [ "${#lines[@]}" -eq 2 ]
  [ "$(grep -c '^event listen --resource https://github.com/o/r/pull/' "$FX/calls")" -eq 2 ]
}

@test "a PR already merged at the start ends its stream with no subscription" {
  pr 5 closed aaaaaaaa clean true
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5
  [ "$status" -eq 0 ]
  [ "$output" = "o/r#5 merged" ]
  ! grep -q '^event listen --resource' "$FX/calls"
}

@test "a stream that drops while the PR is open falls back to the bounded pr-ready.sh --delta poll" {
  stream 5 <<'S'
attached; reads 2
ev check_suite.status.changed; reads 3
S
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5 --poll 30 --polls 2
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"pr-watch: fallback=poll reason=stream-dropped pr=5 exit=0 stderr=Listening for events on https://github.com/o/r/pull/5 last-event=com.github.pull_request.check_suite.status.changed.v1"* ]]
  [[ "$stderr" == *"pr-watch: wait 30"* ]]
  [[ "$stderr" == *"bound reached (2 passes)"* ]]
  [ "$output" = "o/r#5 poll READY -
o/r#5 poll READY -" ]
  [ "$(cat "$BATS_TEST_TMPDIR/pr-ready-calls")" = "pr-ready --repo o/r --delta
pr-ready --repo o/r --delta" ]
}

@test "gh's exit status names the fallback: 8 is the --timeout, 4 is auth; the poll runs once" {
  stream 5 <<'S'
attached; reads 2
exit 8
S
  stream 6 <<'S'
echo "To get started with GitHub CLI, please run:  gh auth login" >&2
exit 4
S
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5,6 --polls 1
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"pr-watch: fallback=poll reason=timeout pr=5 exit=8 stderr=Listening for events on https://github.com/o/r/pull/5"* ]]
  [[ "$stderr" == *"pr-watch: fallback=poll reason=auth pr=6 exit=4 stderr=To get started with GitHub CLI, please run:  gh auth login"* ]]
  [ "$(cat "$BATS_TEST_TMPDIR/pr-ready-calls")" = "pr-ready --repo o/r --delta" ]
}

@test "a gh that refuses 'event listen' falls back to the poll, says so once with gh's error, and stops reading" {
  touch "$FX/no-listen"
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5,6 --polls 1
  [ "$status" -eq 0 ]
  [ "$(grep -c 'fallback=poll reason=no-gh-event' <<<"$stderr")" -eq 1 ]
  [[ "$stderr" == *"exit=1 stderr=unknown command \"listen\" for \"gh event\""* ]]
  [ "$output" = "o/r#5 poll READY -" ]
  [ "$(grep -c 'pulls/5/reviews' "$FX/calls")" -eq 1 ]
}

@test "gh with no 'event listen' falls back to the poll and says so" {
  touch "$FX/no-event"
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5 --polls 1
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"pr-watch: fallback=poll reason=no-gh-event"* ]]
  [[ "$stderr" != *"pr-watch: wait"* ]]
  [ "$output" = "o/r#5 poll READY -" ]
  ! grep -q '^event listen --resource' "$FX/calls"
}

@test "more open PRs than --cap: no subscription, the poll instead" {
  run --separate-stderr "$SCRIPTS/pr-watch.sh" watch --repo o/r --prs 5,6,7 --cap 2 --polls 1
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"pr-watch: fallback=poll reason=cap (3 PRs > --cap 2)"* ]]
  ! grep -q '^event listen --resource' "$FX/calls"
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
