#!/usr/bin/env bats
# external-lane.sh (#433): external agent lanes kept in lanes.tsv, keyed by session ID and branch;
# a reservation that dedupes a session still working with no PR, the per-agent hourly dispatch cap,
# bind/release, reconcile against the live sessions, and the free-candidate pool check. Also
# lane-claim.sh rekey, which bind uses. Run: bats external-lane.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  ROOT="$(cd "$SCRIPTS/../../.." && pwd)"
  export ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state" ORCHESTRATE_NOW=1800000000
  unset ORCHESTRATE_EXTERNAL_HOURLY_CAP
  STATE="$ORCHESTRATE_STATE_DIR/o__r"; mkdir -p "$STATE" "$BATS_TEST_TMPDIR/bin"
  # Open PRs: the contents of $T/prs (default none); every call is logged.
  cat >"$BATS_TEST_TMPDIR/bin/gh" <<STUB
#!/usr/bin/env bash
echo "gh \$*" >>"$BATS_TEST_TMPDIR/gh-calls"
if [ -f "$BATS_TEST_TMPDIR/prs" ]; then cat "$BATS_TEST_TMPDIR/prs"; else echo '[]'; fi
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/gh"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
}

ext() { "$SCRIPTS/external-lane.sh" "$@" --repo o/r; }
reserve() { ext reserve --issues "$1" --branch "work/${1%%,*}-x" "${@:2}"; }

@test "reserve claims the issue as a pending lane and logs the dispatch" {
  run --separate-stderr reserve 7 --agent bot
  [ "$status" -eq 0 ]
  [ "$output" = "ok: lane ext:pending-7 claimed issues 7 files -" ]
  [ "$(cat "$STATE/lanes.tsv")" = $'ext:pending-7\twork/7-x\t7\t\texternal:bot\tactive' ]
  [ "$(cat "$STATE/external-dispatch.log")" = $'1800000000\tbot\t7' ]
  run ext list
  [ "$output" = "pending ext:pending-7 branch work/7-x issues 7 agent external:bot reserved 2027-01-15T08:00:00Z" ]
}

@test "a session still working with no PR blocks a second dispatch for its issue" {
  reserve 7
  ext bind --issues 7 --session conv-1
  run reserve 7
  [ "$status" -eq 3 ]
  [ "$output" = "conflict: lane ext:conv-1 has issue 7" ]
  [ "$(wc -l <"$STATE/external-dispatch.log")" -eq 1 ]
}

@test "an issue a local lane or an open PR already covers is refused" {
  printf 'wt-a\twork/8-a\t8\ta.ts\t-\tactive\n' >"$STATE/lanes.tsv"
  run reserve 8
  [ "$status" -eq 3 ]
  [ "$output" = "conflict: lane wt-a has issue 8" ]
  echo '[{"number":41,"title":"t","body":"Closes #9","closingIssuesReferences":[],"files":[]}]' >"$BATS_TEST_TMPDIR/prs"
  run reserve 9
  [ "$status" -eq 3 ]
  [ "$output" = "conflict: PR 41 covers issue 9" ]
  [ ! -e "$STATE/external-dispatch.log" ]
}

@test "the hourly cap holds a dispatch back until the oldest one in the window ages out" {
  printf '%s\tbot\t1\n%s\tbot\t2\n%s\tother\t3\n%s\tbot\t4\n' 1799990000 1799997000 1799998000 1799999000 \
    >"$STATE/external-dispatch.log"
  run reserve 5 --agent bot --cap 2
  [ "$status" -eq 5 ]
  [ "$output" = "wait: bot had 2 dispatches in the last hour (cap 2); not before 2027-01-15T08:10:00Z" ]
  [ ! -e "$STATE/lanes.tsv" ] || [ ! -s "$STATE/lanes.tsv" ]
  ORCHESTRATE_EXTERNAL_HOURLY_CAP=3 run reserve 5 --agent bot
  [ "$status" -eq 0 ]
  # Another agent has its own cap.
  run reserve 6 --agent other --cap 2
  [ "$status" -eq 0 ]
}

@test "bind rekeys the pending lane to the session; one task per conversation" {
  reserve 7
  reserve 8
  run ext bind --issues 7 --session conv-1
  [ "$status" -eq 0 ]
  [ "$output" = "lane ext:pending-7: now ext:conv-1" ]
  run ext bind --issues 8 --session conv-1
  [ "$status" -eq 3 ]
  [[ "$output" == "refused: session conv-1 already holds an active lane"* ]]
  run ext bind --issues 9 --session conv-2
  [ "$status" -eq 3 ]
  [ "$output" = "no active lane ext:pending-9" ]
  run ext list
  [ "${lines[0]}" = "lane ext:conv-1 branch work/7-x issues 7 agent external:external" ]
  [[ "${lines[1]}" == "pending ext:pending-8 "* ]]
}

@test "release ends a dropped reservation, freeing the issue but keeping the dispatch counted" {
  reserve 7 --cap 1
  run ext release --issues 7
  [ "$status" -eq 0 ]
  [ "$output" = "lane ext:pending-7: abandoned" ]
  run ext list
  [ -z "$output" ]
  run reserve 7 --cap 1
  [ "$status" -eq 5 ]
  ORCHESTRATE_NOW=1800003601 run reserve 7 --cap 1
  [ "$status" -eq 0 ]
}

@test "reconcile reports unknown live sessions, dead lanes and stale reservations; --apply ends the dead" {
  reserve 1; ext bind --issues 1 --session conv-a
  reserve 2; ext bind --issues 2 --session conv-b
  reserve 3
  printf '# live sessions\nconv-a\n  conv-z  \n\n' >"$BATS_TEST_TMPDIR/live"
  run ext reconcile --live "$BATS_TEST_TMPDIR/live"
  [ "$status" -eq 0 ]
  [ "$output" = $'unknown: conv-z\ndead: conv-b issues 2\npending: issue 3 reserved 2027-01-15T08:00:00Z' ]
  grep -q $'^ext:conv-b\t.*\tactive$' "$STATE/lanes.tsv"
  run ext reconcile --live "$BATS_TEST_TMPDIR/live" --apply
  [ "$status" -eq 0 ]
  grep -q $'^ext:conv-b\t.*\tabandoned$' "$STATE/lanes.tsv"
  run ext reconcile --live "$BATS_TEST_TMPDIR/live"
  [ "$output" = $'unknown: conv-z\npending: issue 3 reserved 2027-01-15T08:00:00Z' ]
}

@test "pool flags fewer free candidates than idle lanes" {
  reserve 1; ext bind --issues 1 --session conv-a
  printf 'conv-a\nconv-b\nconv-c\n' >"$BATS_TEST_TMPDIR/live"
  run ext pool --free 1 --live "$BATS_TEST_TMPDIR/live"
  [ "$status" -eq 3 ]
  [ "$output" = "low: 1 free candidates for 2 idle lanes; split large issues into sub-issues, do not file new feature work" ]
  run ext pool --free 2 --live "$BATS_TEST_TMPDIR/live"
  [ "$status" -eq 0 ]
  [ "$output" = "ok: 2 free candidates for 2 idle lanes" ]
}

@test "usage errors exit 2 before any GitHub read or state write" {
  rm -rf "$ORCHESTRATE_STATE_DIR"
  run ext reserve --issues 7 --branch feature/x
  [ "$status" -eq 2 ]; [[ "$output" == *"--branch must be work/7-<slug>"* ]]
  run ext reserve --branch work/7-x
  [ "$status" -eq 2 ]
  run ext reserve --issues 7 --branch work/7-x --cap 0
  [ "$status" -eq 2 ]
  run ext reserve --issues 7 --branch work/7-x --agent "a b"
  [ "$status" -eq 2 ]
  run ext bind --issues 7 --session "a b"
  [ "$status" -eq 2 ]
  run ext bind --session s
  [ "$status" -eq 2 ]
  run ext release
  [ "$status" -eq 2 ]
  run ext reconcile
  [ "$status" -eq 2 ]
  run ext reconcile --live "$BATS_TEST_TMPDIR/nope"
  [ "$status" -eq 2 ]; [[ "$output" == *"cannot read"* ]]
  run ext pool --free x --live /dev/null
  [ "$status" -eq 2 ]
  run "$SCRIPTS/external-lane.sh" nope
  [ "$status" -eq 2 ]; [[ "$output" == *"Usage: external-lane.sh reserve"* ]]
  run ext list --bogus
  [ "$status" -eq 2 ]
  [ ! -e "$BATS_TEST_TMPDIR/gh-calls" ]
  [ ! -e "$ORCHESTRATE_STATE_DIR" ]
}

@test "list and reconcile work with no lanes.tsv yet" {
  run ext list
  [ "$status" -eq 0 ]; [ -z "$output" ]
  printf 'conv-a\n' >"$BATS_TEST_TMPDIR/live"
  run ext reconcile --live "$BATS_TEST_TMPDIR/live"
  [ "$output" = "unknown: conv-a" ]
}

@test "lane-claim.sh rekey keeps the claim and refuses a key already active" {
  printf 'a\twork/1-x\t1\t\t-\tactive\nb\twork/2-x\t2\t\t-\tactive\nc\twork/3-x\t3\t\t-\tdone\n' >"$STATE/lanes.tsv"
  run "$SCRIPTS/lane-claim.sh" rekey --worktree a --to b --repo o/r
  [ "$status" -eq 3 ]; [ "$output" = "lane b is already active" ]
  run "$SCRIPTS/lane-claim.sh" rekey --worktree c --to d --repo o/r
  [ "$status" -eq 3 ]; [ "$output" = "no active lane c" ]
  run "$SCRIPTS/lane-claim.sh" rekey --worktree a --to c --repo o/r
  [ "$status" -eq 0 ]; [ "$output" = "lane a: now c" ]
  [ "$(head -1 "$STATE/lanes.tsv")" = $'c\twork/1-x\t1\t\t-\tactive' ]
  [ ! -e "$STATE/lanes.tsv.tmp" ]
  run "$SCRIPTS/lane-claim.sh" rekey --worktree a --to "x y" --repo o/r
  [ "$status" -eq 2 ]
}

@test "doctrine: external-agents.md, routing and the README name the external lane rules" {
  D="$ROOT/skills/orchestrate/external-agents.md"
  grep -qF "never by title" "$D"
  grep -qF "external-lane.sh\" reserve" "$D"
  grep -qF "REPAIR-START" "$D"
  grep -qF "only merge main in on conflict" "$D"
  grep -qF "Delta review" "$D"
  grep -qF "unlanded upstream" "$D"
  grep -qF "external-lane.sh\" reconcile" "$D"
  grep -qF "external-lane.sh\" pool" "$D"
  grep -qF "external-agents.md" "$ROOT/skills/orchestrate/routing.md"
  grep -qF "external-agents.md" "$ROOT/skills/orchestrate/SKILL.md"
  grep -qF "external-lane.sh\" reconcile" "$ROOT/skills/orchestrate/roles/triage-tick.md"
  grep -qF '`external-lane.sh`' "$ROOT/README.md"
}
