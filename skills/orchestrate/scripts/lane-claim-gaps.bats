#!/usr/bin/env bats
# lane-claim.sh paths the other suites do not reach: an unknown subcommand, and the lock of add and
# set (#520): a leftover .lanes.lock whose holder is dead (pid gone or reused, or pid-less and over
# 10 minutes old) is broken; a live holder's never is, however old; a killed holder's gh read does
# not keep the flock. ORCHESTRATE_LANE_CLAIM_WAIT shortens the 30 s wait for a held lock.
# Run: bats scripts/lane-claim-gaps.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  export ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state"
  STATE="$ORCHESTRATE_STATE_DIR/o__r"; mkdir -p "$STATE" "$BATS_TEST_TMPDIR/bin"
  # No subcommand tested here reads GitHub.
  printf '#!/usr/bin/env bash\necho "gh $*" >>"%s/gh-calls"; exit 9\n' "$BATS_TEST_TMPDIR" >"$BATS_TEST_TMPDIR/bin/gh"
  chmod +x "$BATS_TEST_TMPDIR/bin/gh"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
}

@test "an unknown subcommand is a usage error (exit 2), and nothing is read or written" {
  run "$SCRIPTS/lane-claim.sh" claim --issues 1 --repo o/r
  [ "$status" -eq 2 ]
  [[ "$output" == *"Usage: lane-claim.sh check"* ]]
  [ ! -e "$STATE/lanes.tsv" ]
  [ ! -e "$BATS_TEST_TMPDIR/gh-calls" ]
}

# A gh that answers every read with no open PRs. The first call made while $T/hold exists marks
# $T/blocked and waits (up to 20 s) until hold is removed: a holder kept busy reading GitHub, as on
# the REST fallback with --files. It marks $T/released when it returns.
stub_gh_prs() {
  cat >"$BATS_TEST_TMPDIR/bin/gh" <<STUB
#!/usr/bin/env bash
T="$BATS_TEST_TMPDIR"
echo "gh \$*" >>"\$T/gh-calls"
if [ -e "\$T/hold" ] && mkdir "\$T/blocked" 2>/dev/null; then
  for i in \$(seq 1 200); do [ -e "\$T/hold" ] || break; sleep 0.1; done
  touch "\$T/released"
fi
echo '[]'
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/gh"
}
# wait_for PATH: up to 10 s for PATH to exist.
wait_for() {
  local i
  for ((i = 0; i < 100; i++)); do [ -e "$1" ] && return 0; sleep 0.1; done
  echo "timed out waiting for $1" >&2
  return 1
}
# age_min PATH MINUTES: set PATH's mtime MINUTES minutes in the past.
age_min() { perl -e '$t = time - 60 * $ARGV[1]; utime($t, $t, $ARGV[0]) or exit 1' "$1" "$2"; }
lstart() { ps -o lstart= -p "$1" | sed 's/^ *//; s/ *$//; s/  */ /g'; }
add() { "$SCRIPTS/lane-claim.sh" add --worktree "$1" --branch "work/$2-x" --issues "$2" --files "$3" --repo o/r; }

@test "add and set take and free the lock: nothing left behind but the flock file (#520)" {
  stub_gh_prs
  run --separate-stderr add wt-a 1 a.ts
  [ "$status" -eq 0 ]
  [ "$output" = "ok: lane wt-a claimed issues 1 files a.ts" ]
  [ -z "$stderr" ]
  run --separate-stderr "$SCRIPTS/lane-claim.sh" set --worktree wt-a --status done --repo o/r
  [ "$status" -eq 0 ]
  [ "$output" = "lane wt-a: done" ]
  [ -z "$stderr" ]
  [ "$(cat "$STATE/lanes.tsv")" = $'wt-a\twork/1-x\t1\ta.ts\t-\tdone' ]
  [ ! -e "$STATE/.lanes.lock" ]
  [ -f "$STATE/.lanes.flock" ]
  [ ! -s "$STATE/.lanes.flock" ]
  ORCHESTRATE_LANE_CLAIM_WAIT=x run add wt-b 2 b.ts
  [ "$status" -eq 2 ]
  [[ "$output" == *"ORCHESTRATE_LANE_CLAIM_WAIT must be whole seconds"* ]]
}

@test "set changes only the active row of a key used again; an ended row keeps its status" {
  printf 'wt-a\twork/1-a\t1\ta.ts\t-\tmerged\nwt-a\twork/2-a\t2\ta.ts\t-\tactive\n' >"$STATE/lanes.tsv"
  run "$SCRIPTS/lane-claim.sh" set --worktree wt-a --status abandoned --repo o/r
  [ "$status" -eq 0 ]
  [ "$output" = "lane wt-a: abandoned" ]
  [ "$(cut -f6 "$STATE/lanes.tsv")" = $'merged\nabandoned' ]
  run "$SCRIPTS/lane-claim.sh" set --worktree wt-a --status done --repo o/r
  [ "$status" -eq 3 ]
  [ "$output" = "no active lane wt-a" ]
  [ "$(cut -f6 "$STATE/lanes.tsv")" = $'merged\nabandoned' ]
  [ ! -e "$STATE/lanes.tsv.tmp" ]
}

@test "a .lanes.lock whose holder's pid is dead is broken by the next add, however fresh (#520)" {
  stub_gh_prs
  sh -c 'exit 0' &
  dead=$!
  wait "$dead"
  mkdir "$STATE/.lanes.lock"
  echo "$dead" >"$STATE/.lanes.lock/pid"
  echo "Thu Jan 1 00:00:00 2026" >"$STATE/.lanes.lock/start"
  ORCHESTRATE_LANE_CLAIM_WAIT=2 run --separate-stderr add wt-a 1 a.ts
  [ "$status" -eq 0 ]
  [ "$output" = "ok: lane wt-a claimed issues 1 files a.ts" ]
  [[ "$stderr" == *"removing $STATE/.lanes.lock, a lock whose holder is gone (pid $dead)"* ]]
  [ ! -e "$STATE/.lanes.lock" ]
  [ "$(cut -f1 "$STATE/lanes.tsv")" = wt-a ]
}

@test "a .lanes.lock whose pid is alive with another start time (a reused pid) is broken (#520)" {
  printf 'wt-a\twork/1-a\t1\ta.ts\t-\tactive\n' >"$STATE/lanes.tsv"
  mkdir "$STATE/.lanes.lock"
  echo "$$" >"$STATE/.lanes.lock/pid"
  echo "Thu Jan 1 00:00:00 2026" >"$STATE/.lanes.lock/start"
  ORCHESTRATE_LANE_CLAIM_WAIT=2 run --separate-stderr "$SCRIPTS/lane-claim.sh" set --worktree wt-a --status done --repo o/r
  [ "$status" -eq 0 ]
  [ "$output" = "lane wt-a: done" ]
  [[ "$stderr" == *"a lock whose holder is gone (pid $$)"* ]]
  [ "$(cut -f6 "$STATE/lanes.tsv")" = done ]
  [ ! -e "$STATE/.lanes.lock" ]
}

@test "a pid-less .lanes.lock is waited on until it is 10 minutes old, then broken (#520)" {
  printf 'wt-a\twork/1-a\t1\ta.ts\t-\tactive\n' >"$STATE/lanes.tsv"
  # An older copy's lock, or a run killed before its pid write: 7 minutes old is still held.
  mkdir "$STATE/.lanes.lock"
  age_min "$STATE/.lanes.lock" 7
  ORCHESTRATE_LANE_CLAIM_WAIT=0 run "$SCRIPTS/lane-claim.sh" set --worktree wt-a --status done --repo o/r
  [ "$status" -eq 4 ]
  [ "$output" = "lane-claim.sh: lanes.tsv is locked" ]
  [ -d "$STATE/.lanes.lock" ]
  [ "$(cut -f6 "$STATE/lanes.tsv")" = active ]
  age_min "$STATE/.lanes.lock" 11
  ORCHESTRATE_LANE_CLAIM_WAIT=0 run --separate-stderr "$SCRIPTS/lane-claim.sh" set --worktree wt-a --status done --repo o/r
  [ "$status" -eq 0 ]
  [ "$output" = "lane wt-a: done" ]
  [[ "$stderr" == *"removing $STATE/.lanes.lock, a lock whose holder is gone"* ]]
  [ "$(cut -f6 "$STATE/lanes.tsv")" = done ]
  [ ! -e "$STATE/.lanes.lock" ]
}

@test "a live holder's lock is never broken, even when it is over 5 minutes old (#520)" {
  stub_gh_prs
  touch "$BATS_TEST_TMPDIR/hold"
  # The script itself in the background (not the add function), so $! is its pid.
  "$SCRIPTS/lane-claim.sh" add --worktree wt-a --branch work/1-x --issues 1 --files a.ts --repo o/r >"$BATS_TEST_TMPDIR/a.out" 2>&1 3>&- &
  a=$!
  wait_for "$BATS_TEST_TMPDIR/blocked"
  # The holder is still reading GitHub; its lock has grown old.
  age_min "$STATE/.lanes.lock" 20
  ORCHESTRATE_LANE_CLAIM_WAIT=1 run add wt-b 2 b.ts
  [ "$status" -eq 4 ]
  [ "$output" = "lane-claim.sh: lanes.tsv is locked" ]
  [ "$(cat "$STATE/.lanes.lock/pid")" = "$a" ]
  rm -f "$BATS_TEST_TMPDIR/hold"
  wait "$a"
  [ "$(cat "$BATS_TEST_TMPDIR/a.out")" = "ok: lane wt-a claimed issues 1 files a.ts" ]
  [ "$(cut -f1 "$STATE/lanes.tsv")" = wt-a ]
  [ ! -e "$STATE/.lanes.lock" ]
}

@test "a killed holder's gh read, still running, does not keep the lock (#520)" {
  stub_gh_prs
  touch "$BATS_TEST_TMPDIR/hold"
  "$SCRIPTS/lane-claim.sh" add --worktree wt-a --branch work/1-x --issues 1 --files a.ts --repo o/r >/dev/null 2>&1 3>&- &
  a=$!
  wait_for "$BATS_TEST_TMPDIR/blocked"
  kill -9 "$a"
  wait "$a" || true
  # Its gh child still runs (it has not marked released); the lock must be free all the same.
  [ ! -e "$BATS_TEST_TMPDIR/released" ]
  ORCHESTRATE_LANE_CLAIM_WAIT=5 run --separate-stderr add wt-b 2 b.ts
  [ "$status" -eq 0 ]
  [ "$output" = "ok: lane wt-b claimed issues 2 files b.ts" ]
  [[ "$stderr" == *"a lock whose holder is gone (pid $a)"* ]]
  [ ! -e "$STATE/.lanes.lock" ]
  [ "$(cut -f1 "$STATE/lanes.tsv")" = wt-b ]
  rm -f "$BATS_TEST_TMPDIR/hold"
  wait_for "$BATS_TEST_TMPDIR/released"
}

@test "a dead holder's .lanes.lock with something else in it is left alone; an unopenable flock file is exit 4" {
  printf 'wt-a\twork/1-a\t1\ta.ts\t-\tactive\n' >"$STATE/lanes.tsv"
  sh -c 'exit 0' &
  dead=$!
  wait "$dead"
  mkdir "$STATE/.lanes.lock"
  echo "$dead" >"$STATE/.lanes.lock/pid"
  touch "$STATE/.lanes.lock/other"
  ORCHESTRATE_LANE_CLAIM_WAIT=0 run "$SCRIPTS/lane-claim.sh" set --worktree wt-a --status done --repo o/r
  [ "$status" -eq 4 ]
  [[ "$output" == *"lane-claim.sh: lanes.tsv is locked"* ]]
  [ -f "$STATE/.lanes.lock/other" ]
  [ "$(cut -f6 "$STATE/lanes.tsv")" = active ]
  rm -rf "$STATE/.lanes.lock" "$STATE/.lanes.flock"
  mkdir "$STATE/.lanes.flock"
  run "$SCRIPTS/lane-claim.sh" set --worktree wt-a --status done --repo o/r
  [ "$status" -eq 4 ]
  [ "$output" = "lane-claim.sh: cannot open $STATE/.lanes.flock" ]
  [ "$(cut -f6 "$STATE/lanes.tsv")" = active ]
}

# tombs: how many tombstones (.lanes.lock.dead.*) are left in the state dir.
tombs() { find "$STATE" -maxdepth 1 -name '.lanes.lock.dead.*' | wc -l | tr -d ' '; }

@test "a run killed between the rename and the removal of its release blocks nobody (#531)" {
  stub_gh_prs
  mkdir "$BATS_TEST_TMPDIR/p"
  ORCHESTRATE_LANE_CLAIM_TEST_PAUSE="$BATS_TEST_TMPDIR/p" "$SCRIPTS/lane-claim.sh" add --worktree wt-a --branch work/1-x --issues 1 --files a.ts --repo o/r >/dev/null 2>&1 3>&- &
  a=$!
  wait_for "$BATS_TEST_TMPDIR/p/buried"
  kill -9 "$a"
  wait "$a" || true
  # Killed mid-release: .lanes.lock is gone already, only its tombstone is left.
  [ ! -e "$STATE/.lanes.lock" ]
  [ "$(tombs)" -eq 1 ]
  # One round, no wait: the next add takes the lock at once (not exit 4 for 10 minutes), and
  # sweeps the tombstone.
  ORCHESTRATE_LANE_CLAIM_WAIT=0 run add wt-b 2 b.ts
  [ "$status" -eq 0 ]
  [ "$output" = "ok: lane wt-b claimed issues 2 files b.ts" ]
  [ "$(tombs)" -eq 0 ]
  [ ! -e "$STATE/.lanes.lock" ]
  [ "$(cut -f1 "$STATE/lanes.tsv" | tr '\n' ' ')" = "wt-a wt-b " ]
}

@test "a run killed between the rename and the removal of a dead holder's lock blocks nobody (#531)" {
  stub_gh_prs
  mkdir "$BATS_TEST_TMPDIR/p"
  sh -c 'exit 0' &
  dead=$!
  wait "$dead"
  mkdir "$STATE/.lanes.lock"
  echo "$dead" >"$STATE/.lanes.lock/pid"
  echo "Thu Jan 1 00:00:00 2026" >"$STATE/.lanes.lock/start"
  ORCHESTRATE_LANE_CLAIM_TEST_PAUSE="$BATS_TEST_TMPDIR/p" "$SCRIPTS/lane-claim.sh" add --worktree wt-a --branch work/1-x --issues 1 --files a.ts --repo o/r >/dev/null 2>&1 3>&- &
  a=$!
  wait_for "$BATS_TEST_TMPDIR/p/buried"
  kill -9 "$a"
  wait "$a" || true
  [ ! -e "$STATE/.lanes.lock" ]
  [ "$(tombs)" -eq 1 ]
  ORCHESTRATE_LANE_CLAIM_WAIT=0 run add wt-b 2 b.ts
  [ "$status" -eq 0 ]
  [ "$(tombs)" -eq 0 ]
  [ "$(cut -f1 "$STATE/lanes.tsv")" = wt-b ]
}

@test "a live run mid-release keeps the flock: its tombstone is not swept, and the next run waits (#531)" {
  stub_gh_prs
  mkdir "$BATS_TEST_TMPDIR/p"
  ORCHESTRATE_LANE_CLAIM_TEST_PAUSE="$BATS_TEST_TMPDIR/p" "$SCRIPTS/lane-claim.sh" add --worktree wt-a --branch work/1-x --issues 1 --files a.ts --repo o/r >/dev/null 2>&1 3>&- &
  a=$!
  wait_for "$BATS_TEST_TMPDIR/p/buried"
  ORCHESTRATE_LANE_CLAIM_WAIT=1 run add wt-b 2 b.ts
  [ "$status" -eq 4 ]
  [ "$output" = "lane-claim.sh: lanes.tsv is locked" ]
  [ "$(tombs)" -eq 1 ]
  touch "$BATS_TEST_TMPDIR/p/go"
  wait "$a"
  [ "$(tombs)" -eq 0 ]
  [ ! -e "$STATE/.lanes.lock" ]
  [ "$(cut -f1 "$STATE/lanes.tsv")" = wt-a ]
}
