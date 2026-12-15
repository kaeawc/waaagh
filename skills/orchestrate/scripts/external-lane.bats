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

# A test that failed while a reserve waited on its gate ($T/go): let it go, so nothing outlives it.
teardown() {
  if [ -p "$BATS_TEST_TMPDIR/go" ] && [ -e "$BATS_TEST_TMPDIR/blocked" ]; then echo go >"$BATS_TEST_TMPDIR/go"; fi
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

@test "reconcile --apply refuses an empty live list: every bound lane would read dead" {
  reserve 1; ext bind --issues 1 --session conv-a
  reserve 2; ext bind --issues 2 --session conv-b
  printf '# nothing found\n\n' >"$BATS_TEST_TMPDIR/live"
  run ext reconcile --live "$BATS_TEST_TMPDIR/live"
  [ "$status" -eq 0 ]
  [ "$output" = $'dead: conv-a issues 1\ndead: conv-b issues 2' ]
  run ext reconcile --live "$BATS_TEST_TMPDIR/live" --apply --force
  [ "$status" -eq 3 ]
  [ "${lines[2]}" = "refused: $BATS_TEST_TMPDIR/live lists no live session; --apply needs the complete list (nothing ended)" ]
  [ "$(cut -f6 "$STATE/lanes.tsv")" = $'active\nactive' ]
  run reserve 1
  [ "$status" -eq 3 ]
}

@test "reconcile --apply refuses to end more than half the bound lanes without --force" {
  reserve 1; ext bind --issues 1 --session conv-a
  reserve 2; ext bind --issues 2 --session conv-b
  reserve 3; ext bind --issues 3 --session conv-c
  printf 'conv-a\n' >"$BATS_TEST_TMPDIR/live"
  run ext reconcile --live "$BATS_TEST_TMPDIR/live" --apply
  [ "$status" -eq 3 ]
  [ "${lines[2]}" = "refused: --apply would end 2 of 3 bound lanes; check the live list is complete, or add --force (nothing ended)" ]
  [ "$(cut -f6 "$STATE/lanes.tsv")" = $'active\nactive\nactive' ]
  run ext reconcile --live "$BATS_TEST_TMPDIR/live" --apply --force
  [ "$status" -eq 0 ]
  [ "$(cut -f6 "$STATE/lanes.tsv")" = $'active\nabandoned\nabandoned' ]
}

@test "parallel reserves under a cap of 1: exactly one succeeds and one dispatch is logged" {
  local i pids="" ok=0 capped=0 rc
  for i in 1 2 3 4; do
    "$SCRIPTS/external-lane.sh" reserve --issues "1$i" --branch "work/1$i-x" --cap 1 --agent bot --repo o/r \
      >"$BATS_TEST_TMPDIR/out.$i" 2>&1 3>&- &
    pids+="$! "
  done
  for i in $pids; do
    rc=0
    wait "$i" || rc=$?
    if [ "$rc" -eq 0 ]; then ok=$((ok + 1)); fi
    if [ "$rc" -eq 5 ]; then capped=$((capped + 1)); fi
  done
  [ "$ok" -eq 1 ]
  [ "$capped" -eq 3 ]
  [ "$(wc -l <"$STATE/external-dispatch.log" | tr -d ' ')" -eq 1 ]
  [ "$(cut -f6 "$STATE/lanes.tsv")" = active ]
  [ ! -e "$STATE/external-dispatch/.lock" ]
}

@test "a reservation past the pending TTL is expired: reserve claims its issue again, reconcile ends it" {
  reserve 7
  reserve 8
  ORCHESTRATE_NOW=1800003600 run reserve 7
  [ "$status" -eq 3 ]
  [ "$output" = "conflict: lane ext:pending-7 has issue 7" ]
  printf 'conv-z\n' >"$BATS_TEST_TMPDIR/live"
  ORCHESTRATE_NOW=1800007201 run ext reconcile --live "$BATS_TEST_TMPDIR/live"
  [ "$output" = $'unknown: conv-z\nexpired: issue 7 reserved 2027-01-15T08:00:00Z\nexpired: issue 8 reserved 2027-01-15T08:00:00Z' ]
  ORCHESTRATE_NOW=1800000100 run ext reconcile --live "$BATS_TEST_TMPDIR/live" --ttl 60
  [[ "$output" == *"expired: issue 7 "* ]]
  ORCHESTRATE_NOW=1800007201 run --separate-stderr reserve 7
  [ "$status" -eq 0 ]
  [ "$output" = "ok: lane ext:pending-7 claimed issues 7 files -" ]
  [ "$stderr" = "expired: issue 7 reserved 2027-01-15T08:00:00Z; ending ext:pending-7" ]
  [ "$(grep -c $'^ext:pending-7\t.*\tabandoned$' "$STATE/lanes.tsv")" -eq 1 ]
  [ "$(grep -c $'^ext:pending-7\t.*\tactive$' "$STATE/lanes.tsv")" -eq 1 ]
  ORCHESTRATE_NOW=1800007201 run ext reconcile --live "$BATS_TEST_TMPDIR/live" --apply
  [ "$status" -eq 0 ]
  [ "$(grep -c $'^ext:pending-8\t.*\tabandoned$' "$STATE/lanes.tsv")" -eq 1 ]
  [ "$(grep -c $'^ext:pending-7\t.*\tactive$' "$STATE/lanes.tsv")" -eq 1 ]
  run ext reconcile --live "$BATS_TEST_TMPDIR/live" --ttl 0
  [ "$status" -eq 2 ]
}

@test "reconcile --apply waits for a reserve holding the dispatch lock, then sees its fresh row (#738)" {
  local T="$BATS_TEST_TMPDIR" rpid cpid
  reserve 7
  printf 'conv-z\n' >"$T/live"
  mkfifo "$T/entered" "$T/go"
  # The first open-PR read (inside the reserve's claim, under the dispatch lock) waits for "go".
  cat >"$T/bin/gh" <<STUB
#!/usr/bin/env bash
if [ -p "$T/go" ]; then
  echo in >"$T/entered"
  read -r _ <"$T/go"
  rm -f "$T/go"
fi
echo '[]'
STUB
  ORCHESTRATE_NOW=1800007201 "$SCRIPTS/external-lane.sh" reserve --issues 7 --branch work/7-x --repo o/r \
    >"$T/reserve.out" 2>&1 3>&- &
  rpid=$!
  read -r _ <"$T/entered"
  touch "$T/blocked"
  # The reserve has ended the expired row and not yet claimed the issue again.
  ORCHESTRATE_EXTERNAL_LOCK_WAIT=0 ORCHESTRATE_NOW=1800007201 run ext reconcile --live "$T/live" --apply
  [ "$status" -eq 4 ]
  [[ "$output" == *"the dispatch lock ($STATE/external-dispatch) is held; try again" ]]
  ORCHESTRATE_NOW=1800007201 "$SCRIPTS/external-lane.sh" reconcile --live "$T/live" --apply --repo o/r \
    >"$T/reconcile.out" 2>&1 3>&- &
  cpid=$!
  echo go >"$T/go"
  wait "$rpid"
  wait "$cpid"
  [ "$(cat "$T/reconcile.out")" = $'unknown: conv-z\npending: issue 7 reserved 2027-01-15T10:00:01Z' ]
  [ "$(cut -f1,6 "$STATE/lanes.tsv")" = $'ext:pending-7\tabandoned\next:pending-7\tactive' ]
}

@test "reserve logs the dispatch before it claims, and takes the line back when the claim fails (#738)" {
  local T="$BATS_TEST_TMPDIR"
  # The open-PR read runs inside the claim: copy the dispatch log as it stands then.
  cat >"$T/bin/gh" <<STUB
#!/usr/bin/env bash
cat "$STATE/external-dispatch.log" >"$T/log-at-claim"
if [ -f "$T/gh-fails" ]; then exit 1; fi
echo '[]'
STUB
  reserve 7 --agent bot --cap 1
  [ "$(cat "$T/log-at-claim")" = $'1800000000\tbot\t7' ]
  # A reserve killed during that claim leaves the row and its counted dispatch.
  run reserve 8 --agent bot --cap 1
  [ "$status" -eq 5 ]
  run reserve 7 --agent other
  [ "$status" -eq 3 ]
  [ "$(cat "$T/log-at-claim")" = $'1800000000\tbot\t7\n1800000000\tother\t7' ]
  [ "$(cat "$STATE/external-dispatch.log")" = $'1800000000\tbot\t7' ]
  touch "$T/gh-fails"
  run reserve 9 --agent other
  [ "$status" -eq 4 ]
  [ "$(cat "$STATE/external-dispatch.log")" = $'1800000000\tbot\t7' ]
}

@test "a pending row with no logged dispatch (an older reserve killed before its log line) is expired (#738)" {
  printf 'ext:pending-7\twork/7-x\t7\t\texternal:bot\tactive\n' >"$STATE/lanes.tsv"
  printf 'conv-z\n' >"$BATS_TEST_TMPDIR/live"
  run ext reconcile --live "$BATS_TEST_TMPDIR/live"
  [ "$status" -eq 0 ]
  [ "$output" = $'unknown: conv-z\nexpired: issue 7 reserved -' ]
  run ext reconcile --live "$BATS_TEST_TMPDIR/live" --apply
  [ "$status" -eq 0 ]
  [ "$(cut -f6 "$STATE/lanes.tsv")" = abandoned ]
  printf 'ext:pending-8\twork/8-x\t8\t\texternal:bot\tactive\n' >>"$STATE/lanes.tsv"
  run --separate-stderr reserve 8
  [ "$status" -eq 0 ]
  [ "$stderr" = "expired: issue 8 reserved -; ending ext:pending-8" ]
}

@test "reconcile --apply says so when a lane ended between its read and its end (#738)" {
  local T="$BATS_TEST_TMPDIR"
  reserve 1
  ext bind --issues 1 --session conv-a
  reserve 2
  ext bind --issues 2 --session conv-b
  # A copy whose lane-claim.sh ends the row itself just before every set, as a release would.
  mkdir "$T/s"
  cp "$SCRIPTS"/*.sh "$T/s/"
  printf '#!/usr/bin/env bash\nif [ "$1" = set ]; then "%s/lane-claim.sh" "$@" >/dev/null; fi\nexec "%s/lane-claim.sh" "$@"\n' \
    "$SCRIPTS" "$SCRIPTS" >"$T/s/lane-claim.sh"
  printf 'conv-a\n' >"$T/live"
  run "$T/s/external-lane.sh" reconcile --live "$T/live" --apply --repo o/r
  [ "$status" -eq 0 ]
  [ "$output" = $'dead: conv-b issues 2\nno active lane ext:conv-b (ended since reconcile read it; skipped)' ]
  [ "$(cut -f6 "$STATE/lanes.tsv")" = $'active\nabandoned' ]
}

@test "release with only an ended reservation reports no active lane; an ended bound row keeps its status" {
  reserve 7
  ext release --issues 7
  run ext release --issues 7
  [ "$status" -eq 3 ]
  [ "$output" = "no active lane ext:pending-7" ]
  [ "$(cut -f6 "$STATE/lanes.tsv")" = abandoned ]
  reserve 8; ext bind --issues 8 --session conv-a
  "$SCRIPTS/lane-claim.sh" set --worktree ext:conv-a --status merged --repo o/r
  reserve 9; ext bind --issues 9 --session conv-a
  printf 'conv-b\n' >"$BATS_TEST_TMPDIR/live"
  run ext reconcile --live "$BATS_TEST_TMPDIR/live" --apply --force
  [ "$status" -eq 0 ]
  [ "$output" = $'unknown: conv-b\ndead: conv-a issues 9' ]
  [ "$(cut -f3,6 "$STATE/lanes.tsv")" = $'7\tabandoned\n8\tmerged\n9\tabandoned' ]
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
