#!/usr/bin/env bats
# orphan-sweep.sh (#562) against a stubbed spectra: the host-wide orphan count, its thresholds, the
# evidence file and the literal kill line for the owner. Nothing is killed. Run: bats orphan-sweep.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  export ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state" ORCHESTRATE_NOW=1790510400   # 2026-09-27T12:00:00Z
  unset ORCHESTRATE_ORPHAN_MAX_COUNT ORCHESTRATE_ORPHAN_MAX_RSS_MB ORCHESTRATE_ORPHAN_MIN_AGE
  stub_spectra
  mkdir -p "$BATS_TEST_TMPDIR/tmproot/t1" "$BATS_TEST_TMPDIR/wt/lane-a"
  T=$(cd "$BATS_TEST_TMPDIR/tmproot" && pwd -P)
  export ORCHESTRATE_ORPHAN_ROOTS="$T" ORCHESTRATE_WORKTREE_ROOT="$BATS_TEST_TMPDIR/wt"
  W=$(cd "$ORCHESTRATE_WORKTREE_ROOT" && pwd -P)
  ME=$(id -un)
  ST="$ORCHESTRATE_STATE_DIR/o__r"
}

# host PROCESS-JSON...: the host-wide spectra orphans answer, one group holding every process given.
host() { jq -s '{roots: ["/"], groups: [{root: "/", worktree: "/", processes: .}]}' <<<"$*" >"$BATS_TEST_TMPDIR/spectra-orphans-host.json"; }
# proc PID CWD RSS_KIB [COMMAND_LINE] [EXTRA-JSON]: one of this user's processes, an hour old.
proc() {
  jq -nc --argjson pid "$1" --arg cwd "$2" --argjson rss "$3" --arg cl "${4:-/bin/cat}" --arg u "$ME" --argjson x "${5:-{\}}" \
    '{pid: $pid, user: $u, age_seconds: 3600, rss_kib: $rss, cwd: $cwd, cwd_missing: false, command: ($cl | split(" ")[0] | split("/") | last),
      command_line: $cl, daemon_by_design: false} + $x'
}
sweep() { "$SCRIPTS/orphan-sweep.sh" --repo o/r "$@"; }
noise() { # PPID-1 processes with no evidence: an app, another user's, a by-design daemon, one in a root itself
  proc 900 / 500000 "/Applications/Some.app/Contents/MacOS/Some"
  proc 901 "$T/t1" 10 /bin/cat '{"user": "someone-else"}'
  proc 902 "$T/t1" 10 /usr/local/bin/watchman '{"daemon_by_design": true}'
  proc 903 "$T" 10 /bin/cat
}

@test "below the thresholds: the count, RSS and commonest commands only; no finding, no file" {
  host "$(proc 11 "$T/t1" 1024)" "$(proc 12 "$W/lane-a" 2048 "/usr/bin/java -jar x.jar")" "$(proc 13 "$T/t1/deep" 1024)" "$(noise)"
  run sweep
  [ "$status" -eq 0 ]
  [ "$output" = "host-orphans orphans=3 rss_mb=4 top=cat(2),java(1)" ]
  [ ! -e "$ST" ]
  grep -qx "orphans --json --root / --min-age 10m" "$BATS_TEST_TMPDIR/spectra-calls"
  # None at all.
  host "$(noise)"
  run sweep --min-age 1h30m
  [ "$status" -eq 0 ]
  [ "$output" = "host-orphans orphans=0 rss_mb=0 top=-" ]
  grep -qx "orphans --json --root / --min-age 1h30m" "$BATS_TEST_TMPDIR/spectra-calls"
}

@test "past the count threshold: a finding naming the evidence file and a literal kill line" {
  host "$(proc 31 "$T/t1" 10)" "$(proc 7 "$T/t1" 10)" "$(proc 120 "$W/lane-a" 10)" "$(noise)"
  run sweep --max-count 3
  [ "$status" -eq 3 ]
  [ "${lines[0]}" = "host-orphans orphans=3 rss_mb=0 top=cat(3)" ]
  [ "${lines[1]}" = "host-orphans-over count limit=3/1024mb evidence=$ST/orphans-20260927T120000Z.tsv" ]
  [ "${lines[2]}" = "host-orphans-kill kill 7 31 120" ]
  [ "${#lines[@]}" -eq 3 ]
  # The default is 50 processes, and ORCHESTRATE_ORPHAN_MAX_COUNT sets it.
  host "$(for p in $(seq 101 150); do proc "$p" "$T/t1" 1; done)"
  run sweep
  [ "$status" -eq 3 ]
  [[ "${lines[1]}" == "host-orphans-over count limit=50/1024mb "* ]]
  ORCHESTRATE_ORPHAN_MAX_COUNT=51 run sweep
  [ "$status" -eq 0 ]
  [ "$output" = "host-orphans orphans=50 rss_mb=0 top=cat(50)" ]
}

@test "past the RSS threshold: a finding by rss, or by both" {
  host "$(proc 41 "$T/t1" 1048576 "/opt/sim/RuntimeRoot/usr/libexec/backboardd")" "$(proc 42 "$T/t1" 10)"
  run sweep
  [ "$status" -eq 3 ]
  [ "${lines[0]}" = "host-orphans orphans=2 rss_mb=1024 top=backboardd(1),cat(1)" ]
  [[ "${lines[1]}" == "host-orphans-over rss limit=50/1024mb evidence=$ST/orphans-"*.tsv ]]
  [ "${lines[2]}" = "host-orphans-kill kill 41 42" ]
  ORCHESTRATE_ORPHAN_MAX_RSS_MB=2000 run sweep
  [ "$status" -eq 0 ]
  ORCHESTRATE_ORPHAN_MAX_RSS_MB=2000 run sweep --max-rss-mb 1 --max-count 2
  [ "$status" -eq 3 ]
  [[ "${lines[1]}" == "host-orphans-over count+rss limit=2/1mb "* ]]
}

@test "spectra missing or failing: orphans=unknown, exit 1, no file" {
  host "$(proc 11 "$T/t1" 1024)"
  SPECTRA_STUB_FAIL=1 run sweep --max-count 1
  [ "$status" -eq 1 ]
  [ "$output" = "host-orphans orphans=unknown" ]
  SPECTRA="$BATS_TEST_TMPDIR/none" run sweep --max-count 1
  [ "$status" -eq 1 ]
  [ "$output" = "host-orphans orphans=unknown" ]
  echo 'not json' >"$BATS_TEST_TMPDIR/spectra-orphans-host.json"
  run sweep --max-count 1
  [ "$status" -eq 1 ]
  [ "$output" = "host-orphans orphans=unknown" ]
  [ ! -e "$ST" ]
}

@test "the evidence file: a header, then pid ppid start age_s rss_kib command evidence per process, by PID" {
  host "$(proc 52 "$T/t1" 300 "$(printf '/bin/sh -c sleep\t9')")" \
    "$(proc 51 "$W/lane-a/sub" 200 "node x.js" '{"age_seconds": 86400.7}')" \
    "$(proc 53 "$T/gone" 100 /bin/cat '{"cwd_missing": true}')" \
    "$(proc 54 / 4000 "/Library/Developer/CoreSimulator/Volumes/iOS_22A/Runtimes/iOS.simruntime/Contents/Resources/RuntimeRoot/usr/sbin/cfprefsd agent")" \
    "$(proc 55 / 4000 "/Library/Developer/CoreSimulator/RuntimeRoot/sbin/launchd_sim")" \
    "$(proc 56 /Users/x/repo/.claude/worktrees/lane-z 10 /bin/cat)" \
    "$(noise)"
  run sweep --max-count 1
  [ "$status" -eq 3 ]
  f="$ST/orphans-20260927T120000Z.tsv"
  [[ "${lines[1]}" == *" evidence=$f" ]]
  exp=$(printf '# pid\tppid\tstart\tage_s\trss_kib\tcommand\tevidence\n')
  exp+=$'\n'$(printf '51\t1\t2026-09-26T12:00:00Z\t86400\t200\tnode x.js\tcwd-under=%s' "$W")
  exp+=$'\n'$(printf '52\t1\t2026-09-27T11:00:00Z\t3600\t300\t/bin/sh -c sleep 9\tcwd-under=%s' "$T")
  exp+=$'\n'$(printf '53\t1\t2026-09-27T11:00:00Z\t3600\t100\t/bin/cat\tcwd-missing-under=%s' "$T")
  exp+=$'\n'$(printf '54\t1\t2026-09-27T11:00:00Z\t3600\t4000\t/Library/Developer/CoreSimulator/Volumes/iOS_22A/Runtimes/iOS.simruntime/Contents/Resources/RuntimeRoot/usr/sbin/cfprefsd agent\tsim-runtime-no-launchd_sim')
  exp+=$'\n'$(printf '56\t1\t2026-09-27T11:00:00Z\t3600\t10\t/bin/cat\tcwd-under=/Users/x/repo/.claude/worktrees')
  diff <(printf "%s\n" "$exp") "$f"
  # Every line has seven tab-separated fields.
  [ "$(awk -F'\t' 'NF != 7' "$f")" = "" ]
}

@test "the kill line lists exactly the PIDs of the evidence file, and nothing is killed" {
  sleep 60 >/dev/null 2>&1 3>&- & mine=$!
  host "$(proc "$mine" "$T/t1" 10 /bin/sleep)" "$(proc 61 "$T/t1" 10)" "$(proc 62 "$W/lane-a" 10)" "$(noise)"
  run sweep --max-count 2
  kill -0 "$mine"
  kill "$mine"
  [ "$status" -eq 3 ]
  f=${lines[1]##*evidence=}
  want=$(awk -F'\t' '!/^#/ { print $1 }' "$f" | paste -sd' ' -)
  [ "${lines[2]}" = "host-orphans-kill kill $want" ]
  [ "$(wc -w <<<"$want")" -eq 3 ]
}

@test "the newest 20 evidence files are kept" {
  mkdir -p "$ST"
  for i in $(seq 10 34); do : >"$ST/orphans-20260901T0000${i}Z.tsv"; done
  host "$(proc 11 "$T/t1" 1)"
  run sweep --max-count 1
  [ "$status" -eq 3 ]
  [ "$(find "$ST" -name 'orphans-*.tsv' | wc -l | tr -d ' ')" -eq 20 ]
  [ -e "$ST/orphans-20260927T120000Z.tsv" ]
  [ ! -e "$ST/orphans-20260901T000015Z.tsv" ]
  [ -e "$ST/orphans-20260901T000016Z.tsv" ]
}

@test "bad thresholds and durations are usage errors, before spectra runs" {
  for a in "--max-count 0" "--max-count x" "--max-rss-mb -1" "--min-age soon" "--min-age" "--repo"; do
    # shellcheck disable=SC2086 # the flag and its value
    run sweep $a
    [ "$status" -eq 2 ] || { echo "accepted: $a"; false; }
  done
  ORCHESTRATE_ORPHAN_MAX_COUNT=none run sweep
  [ "$status" -eq 2 ]
  [ ! -e "$BATS_TEST_TMPDIR/spectra-calls" ]
}
