#!/usr/bin/env bats
# orphan-sweep.sh (#562) against a stubbed spectra, ps and xcrun: the host-wide orphan count, its
# thresholds, the evidence file, what is left out as live, and the start-time-checked kill line for
# the owner. Nothing is killed. Run: bats orphan-sweep.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  export ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state" ORCHESTRATE_NOW=1790510400   # 2026-09-27T12:00:00Z
  unset ORCHESTRATE_ORPHAN_MAX_COUNT ORCHESTRATE_ORPHAN_MAX_RSS_MB ORCHESTRATE_ORPHAN_MIN_AGE
  stub_spectra
  # ps, xcrun and spectra owner answer from files only (test_helper.bash): no test reads this host.
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH" ORCHESTRATE_ORPHAN_TIMEOUT=20
  : >"$BATS_TEST_TMPDIR/ps-lstart"
  : >"$BATS_TEST_TMPDIR/spectra-cwds"
  # xcrun simctl list devices -j: simctl-devices.json, else no devices; XCRUN_STUB_FAIL=1: exit 1.
  printf '%s\n' '#!/bin/sh' 'echo "$*" >>"$BATS_TEST_TMPDIR/xcrun-calls"' \
    '[ "${XCRUN_STUB_FAIL:-0}" != 1 ] || exit 1' \
    'cat "$BATS_TEST_TMPDIR/simctl-devices.json" 2>/dev/null || echo "{\"devices\": {}}"' >"$BATS_TEST_TMPDIR/bin/xcrun"
  chmod +x "$BATS_TEST_TMPDIR/bin/xcrun"
  # lsof (the claude processes' open directories): lsof-out, else nothing; LSOF_STUB_HANG=1 hangs.
  printf '%s\n' '#!/bin/sh' 'echo "$*" >>"$BATS_TEST_TMPDIR/lsof-calls"' \
    '[ "${LSOF_STUB_HANG:-0}" != 1 ] || exec sleep 30' \
    'cat "$BATS_TEST_TMPDIR/lsof-out" 2>/dev/null || true' >"$BATS_TEST_TMPDIR/bin/lsof"
  chmod +x "$BATS_TEST_TMPDIR/bin/lsof"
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
# killcmd FILE: the kill subcommand's stdout only.
killcmd() { "$SCRIPTS/orphan-sweep.sh" kill --evidence "$1" 2>/dev/null; }
# lstart PID...: each PID's recorded start time, as the ps stub prints it.
lstart() { for p in "$@"; do printf '%s\tMon Sep 21 10:00:%02d 2026\n' "$p" "$((p % 60))"; done >>"$BATS_TEST_TMPDIR/ps-lstart"; }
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
  lstart 7 31 120
  run sweep --max-count 3
  [ "$status" -eq 3 ]
  [ "${lines[0]}" = "host-orphans orphans=3 rss_mb=0 top=cat(3)" ]
  [ "${lines[1]}" = "host-orphans-over count limit=3/1024mb evidence=$ST/orphans-20260927T120000Z.tsv" ]
  [ "${lines[2]}" = "host-orphans-kill $SCRIPTS/orphan-sweep.sh kill --evidence $ST/orphans-20260927T120000Z.tsv" ]
  [ "${#lines[@]}" -eq 3 ]
  run killcmd "$ST/orphans-20260927T120000Z.tsv"
  [ "$status" -eq 0 ]
  [ "$output" = "kill 7 31 120" ]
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
  [[ "${lines[2]}" == "host-orphans-kill $SCRIPTS/orphan-sweep.sh kill --evidence $ST/orphans-"*.tsv ]]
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

@test "the evidence file: a header, then pid ppid start lstart age_s rss_kib command evidence per process, by PID" {
  host "$(proc 52 "$T/t1" 300 "$(printf '/bin/sh -c sleep\t9')")" \
    "$(proc 51 "$W/lane-a/sub" 200 "node x.js" '{"age_seconds": 86400.7}')" \
    "$(proc 53 "$T/gone" 100 /bin/cat '{"cwd_missing": true}')" \
    "$(proc 54 / 4000 "/Library/Developer/CoreSimulator/Volumes/iOS_22A/Runtimes/iOS.simruntime/Contents/Resources/RuntimeRoot/usr/sbin/cfprefsd agent")" \
    "$(proc 55 / 4000 "/Library/Developer/CoreSimulator/RuntimeRoot/sbin/launchd_sim")" \
    "$(proc 56 /Users/x/repo/.claude/worktrees/lane-z 10 /bin/cat)" \
    "$(noise)"
  printf '51\tTue Sep 22 09:08:07 2026\n52\tSat Sep 26  1:02:03 2026\n' >"$BATS_TEST_TMPDIR/ps-lstart"
  run sweep --max-count 1
  [ "$status" -eq 3 ]
  f="$ST/orphans-20260927T120000Z.tsv"
  [[ "${lines[1]}" == *" evidence=$f" ]]
  exp=$(printf '# pid\tppid\tstart\tlstart\tage_s\trss_kib\tcommand\tevidence\n')
  exp+=$'\n'$(printf '51\t1\t2026-09-26T12:00:00Z\tTue Sep 22 09:08:07 2026\t86400\t200\tnode x.js\tcwd-under=%s' "$W")
  exp+=$'\n'$(printf '52\t1\t2026-09-27T11:00:00Z\tSat Sep 26  1:02:03 2026\t3600\t300\t/bin/sh -c sleep 9\tcwd-under=%s' "$T")
  exp+=$'\n'$(printf '53\t1\t2026-09-27T11:00:00Z\t-\t3600\t100\t/bin/cat\tcwd-missing-under=%s' "$T")
  exp+=$'\n'$(printf '54\t1\t2026-09-27T11:00:00Z\t-\t3600\t4000\t/Library/Developer/CoreSimulator/Volumes/iOS_22A/Runtimes/iOS.simruntime/Contents/Resources/RuntimeRoot/usr/sbin/cfprefsd agent\tsim-runtime-no-launchd_sim')
  exp+=$'\n'$(printf '56\t1\t2026-09-27T11:00:00Z\t-\t3600\t10\t/bin/cat\tcwd-under=/Users/x/repo/.claude/worktrees')
  diff <(printf "%s\n" "$exp") "$f"
  # Every line has eight tab-separated fields.
  [ "$(awk -F'\t' 'NF != 8' "$f")" = "" ]
}

@test "the kill line lists exactly the PIDs of the evidence file, and nothing is killed" {
  sleep 60 >/dev/null 2>&1 3>&- & mine=$!
  host "$(proc "$mine" "$T/t1" 10 /bin/sleep)" "$(proc 61 "$T/t1" 10)" "$(proc 62 "$W/lane-a" 10)" "$(noise)"
  # The sleep's start time as the real ps prints it; 62 has none (gone), so it is dropped.
  printf '%s\t%s\n' "$mine" "$(/bin/ps -o lstart= -p "$mine" | sed 's/^ *//; s/ *$//')" >"$BATS_TEST_TMPDIR/ps-lstart"
  lstart 61
  run sweep --max-count 2
  f=${lines[1]##*evidence=}
  [ "$status" -eq 3 ]
  [ "$(awk -F'\t' '!/^#/ { print $1 }' "$f" | paste -sd' ' -)" = "61 62 $mine" ]
  run killcmd "$f"
  kill -0 "$mine"
  kill "$mine"
  [ "$output" = "kill 61 $mine" ]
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

@test "a live process is never named: live children, a live group leader, a live Claude session or lane" {
  mkdir -p "$W/lane-b/sub" "$W/lane-c" "$BATS_TEST_TMPDIR/repo/.claude/worktrees/lane-z/deep" "$T/t2" "$T/t3"
  R=$(cd "$BATS_TEST_TMPDIR/repo" && pwd -P)
  host "$(proc 71 "$T/t1" 10)" \
    "$(proc 72 "$T/t1" 10 /bin/cat '{"descendants": 2}')" \
    "$(proc 73 "$T/t2" 10)" \
    "$(proc 74 "$W/lane-b/sub" 10 "/bin/bash mq5.sh")" \
    "$(proc 75 "$W/lane-c" 10)" \
    "$(proc 76 "$R/.claude/worktrees/lane-z/deep" 10)" \
    "$(proc 77 "$T/t3" 10)" "$(proc 78 "$T/t3" 10)" "$(proc 79 "$T/t3" 10)" "$(noise)"
  # 80 is 71's child; 90 leads 73's group and is not an orphan; 78 leads 77's group and is one.
  printf '%s\n' "71 1 71 0" "80 71 71 0" "72 1 72 0" "73 1 90 0" "90 500 90 0" "77 1 78 0" "78 1 78 0" "79 1 79 0" >"$BATS_TEST_TMPDIR/ps-snapshot"
  # A claude session in lane-b and in lane-z; only a zsh in t3; lane-c is an active lanes.tsv row.
  printf '%s\n' "37043	$W/lane-b	claude" "5000	$R/.claude/worktrees/lane-z	/Applications/x/claude" "5001	$T/t3	zsh" >"$BATS_TEST_TMPDIR/spectra-cwds"
  mkdir -p "$ORCHESTRATE_STATE_DIR/a__b"
  printf '# worktree\tbranch\tissues\tfiles\tagent\tstatus\n%s\tb\t1\t-\topus\tactive\n%s\tb\t2\t-\topus\tmerged\n' "$W/lane-c" "$T/t3" >"$ORCHESTRATE_STATE_DIR/a__b/lanes.tsv"
  lstart 71 72 73 74 75 76 77 78 79
  run sweep --max-count 1
  [ "$status" -eq 3 ]
  [ "${lines[0]}" = "host-orphans orphans=3 rss_mb=0 top=cat(3)" ]
  f="$ST/orphans-20260927T120000Z.tsv"
  [ "$(awk -F'\t' '!/^#/ { print $1, $8 }' "$f" | grep -c excluded=)" -eq 6 ]
  grep -q "^71	.*	excluded=live-children cwd-under=$T$" "$f"
  grep -q "^72	.*	excluded=live-children cwd-under=$T$" "$f"
  grep -q "^73	.*	excluded=group-leader-live cwd-under=$T$" "$f"
  grep -q "^74	.*	excluded=live-session cwd-under=$W$" "$f"
  grep -q "^75	.*	excluded=live-lane cwd-under=$W$" "$f"
  grep -q "^76	.*	excluded=live-session cwd-under=$R/.claude/worktrees$" "$f"
  grep -q "^77	.*	cwd-under=$T$" "$f"
  [ "$(grep -c "^7[789]	.*	excluded=" "$f")" = 0 ]
  grep -qx "owner --under --json .*" "$BATS_TEST_TMPDIR/spectra-calls"
  run killcmd "$f"
  [ "$output" = "kill 77 78 79" ]
  # spectra owner failing: a session could be in any worktree asked about, so those are left out too.
  SPECTRA_STUB_FAIL_OWNER=1 run sweep --max-count 1
  [ "${lines[0]}" = "host-orphans orphans=0 rss_mb=0 top=-" ]
}

@test "kill --evidence: only PIDs whose start time still matches; a reused or gone PID is dropped" {
  host "$(proc 31 "$T/t1" 10)" "$(proc 32 "$T/t1" 10)" "$(proc 33 "$T/t1" 10)" "$(proc 34 "$T/t1" 10)"
  printf '34 1 34 0\n35 34 34 0\n' >"$BATS_TEST_TMPDIR/ps-snapshot"   # 34 has a child: excluded
  lstart 31 32 33 34
  run sweep --max-count 1
  [ "$status" -eq 3 ]
  f="$ST/orphans-20260927T120000Z.tsv"
  [ "$(awk -F'\t' '$1 == 31 { print $4 }' "$f")" = "Mon Sep 21 10:00:31 2026" ]
  # 32 is reused (another start time), 33 is gone; 34 still matches but was excluded.
  printf '31\tMon Sep 21 10:00:31 2026\n32\tWed Sep 30 08:00:00 2026\n34\tMon Sep 21 10:00:34 2026\n' >"$BATS_TEST_TMPDIR/ps-lstart"
  run killcmd "$f"
  [ "$status" -eq 0 ]
  [ "$output" = "kill 31" ]
  run "$SCRIPTS/orphan-sweep.sh" kill --evidence "$f"
  [[ "$output" == *"dropped 32: started Wed Sep 30 08:00:00 2026, recorded Mon Sep 21 10:00:32 2026"* ]]
  [[ "$output" == *"dropped 33: started (gone), recorded Mon Sep 21 10:00:33 2026"* ]]
  [[ "$output" != *"dropped 34"* ]]
  # None left: no kill line, exit 1.
  : >"$BATS_TEST_TMPDIR/ps-lstart"
  run killcmd "$f"
  [ "$status" -eq 1 ]
  [ "$output" = "" ]
  for a in "" "--evidence" "--evidence $BATS_TEST_TMPDIR/none" "--bogus"; do
    # shellcheck disable=SC2086 # the flag and its value
    run "$SCRIPTS/orphan-sweep.sh" kill $a
    [ "$status" -eq 2 ] || { echo "accepted: $a"; false; }
  done
  run "$SCRIPTS/orphan-sweep.sh" kill --help
  [ "$status" -eq 0 ]
}

@test "a hung spectra is bounded: orphans=unknown within the timeout" {
  host "$(proc 11 "$T/t1" 1024)"
  SECONDS=0
  SPECTRA_STUB_HANG=1 ORCHESTRATE_ORPHAN_TIMEOUT=2 run sweep --max-count 1
  took=$SECONDS
  [ "$status" -eq 1 ]
  [ "$output" = "host-orphans orphans=unknown" ]
  # Under bashcov (xtrace on) every line is traced, so the bound is not timed there.
  if [[ $- != *x* ]]; then [ "$took" -lt 10 ]; fi
  ORCHESTRATE_ORPHAN_TIMEOUT=0 run sweep
  [ "$status" -eq 2 ]
}

@test "simulator device processes count only when simctl lists their device as Shutdown; launchd_sim never" {
  dev() { echo "/Users/x/Library/Developer/CoreSimulator/Devices/$1/data/Containers/Bundle/Application/B/My.app/My"; }
  u=AAAAAAAA-0000-0000-0000-00000000000
  ls1="/Library/Developer/PrivateFrameworks/CoreSimulator.framework/Resources/bin/launchd_sim /Users/x/Library/Developer/CoreSimulator/Devices/${u}1/data/var/run/launchd_bootstrap.plist"
  # 91 Shutdown, 92 Booted, 93 not listed, 94 Booting, 95 Shutting Down, 96 a custom set not listed,
  # 97 launchd_sim of the Shutdown device.
  host "$(proc 91 / 2048 "$(dev "${u}1")")" "$(proc 92 / 2048 "$(dev "${u}2")")" "$(proc 93 / 2048 "$(dev "${u}3")")" \
    "$(proc 94 / 2048 "$(dev "${u}4")")" "$(proc 95 / 2048 "$(dev "${u}5")")" \
    "$(proc 96 / 2048 "/Users/x/sets/CoreSimulator/Devices/${u}6/data/My.app/My")" \
    "$(proc 97 / 2048 "$ls1" '{"command": "launchd_sim"}')" "$(noise)"
  jq -n --arg u "$u" '{devices: {"com.apple.CoreSimulator.SimRuntime.iOS-18-0":
    [{udid: ($u + "1"), state: "Shutdown"}, {udid: ($u + "2"), state: "Booted"}, {udid: ($u + "4"), state: "Booting"},
     {udid: ($u + "5"), state: "Shutting Down"}]}}' >"$BATS_TEST_TMPDIR/simctl-devices.json"
  run sweep --max-count 1
  [ "$status" -eq 3 ]
  [ "${lines[0]}" = "host-orphans orphans=1 rss_mb=2 top=My(1)" ]
  f="$ST/orphans-20260927T120000Z.tsv"
  [ "$(awk -F'\t' '!/^#/ { print $1, $8 }' "$f")" = "91 sim-device-not-booted=${u}1" ]
  grep -qx "simctl list devices -j" "$BATS_TEST_TMPDIR/xcrun-calls"
  # simctl unreadable: no device process counts.
  XCRUN_STUB_FAIL=1 run sweep --max-count 1
  [ "$status" -eq 0 ]
  [ "$output" = "host-orphans orphans=0 rss_mb=0 top=-" ]
}

@test "a live session's scratch is never named: a dir a claude process holds, or claude-* temp dirs while one lives" {
  mkdir -p "$T/held/bg" "$T/open-dir" "$T/claude-501/s/1/scratchpad"
  host "$(proc 81 "$T/held/bg" 10 /bin/sleep)" "$(proc 82 "$T/open-dir" 10 /bin/sleep)" \
    "$(proc 83 "$T/claude-501/s/1/scratchpad" 10 /bin/sleep)" "$(proc 84 "$T/t1" 10)" "$(noise)"
  lstart 81 82 83 84
  # Claude 600 has its cwd in held and a directory open in open-dir (lsof -F: p, f, t, n lines).
  printf '%s\n' " 600 /Users/x/Library/Application Support/Claude/claude-code/2.1/claude.app/Contents/MacOS/claude" " 601 /bin/zsh" >"$BATS_TEST_TMPDIR/ps-comm"
  printf '%s\n' p600 fcwd tDIR "n$T/held" f3 tREG "n$T/t1/file" f4 tDIR "n$T/open-dir" f5 tDIR n/ >"$BATS_TEST_TMPDIR/lsof-out"
  TMPDIR="$T" run sweep --max-count 1
  [ "$status" -eq 3 ]
  [ "${lines[0]}" = "host-orphans orphans=1 rss_mb=0 top=cat(1)" ]
  f="$ST/orphans-20260927T120000Z.tsv"
  [ "$(awk -F'\t' '!/^#/ { print $1, $8 }' "$f")" = "81 excluded=session-scratch cwd-under=$T
82 excluded=session-scratch cwd-under=$T
83 excluded=session-scratch cwd-under=$T
84 cwd-under=$T" ]
  grep -qx -- "-w -a -p 600 -Ftn" "$BATS_TEST_TMPDIR/lsof-calls"
  run killcmd "$f"
  [ "$output" = "kill 84" ]
  # The lsof read hangs or fails while claude lives: a session could hold any of them.
  SECONDS=0
  LSOF_STUB_HANG=1 ORCHESTRATE_ORPHAN_TIMEOUT=2 run sweep --max-count 1
  took=$SECONDS
  [ "${lines[0]}" = "host-orphans orphans=0 rss_mb=0 top=-" ]
  if [[ $- != *x* ]]; then [ "$took" -lt 10 ]; fi
  # No claude process alive: the same processes all count, and lsof is not run.
  : >"$BATS_TEST_TMPDIR/ps-comm"
  rm -f "$BATS_TEST_TMPDIR/lsof-calls"
  TMPDIR="$T" run sweep --max-count 1
  [ "${lines[0]}" = "host-orphans orphans=4 rss_mb=0 top=sleep(3),cat(1)" ]
  [ ! -e "$BATS_TEST_TMPDIR/lsof-calls" ]
}

@test "an empty or tabbed field cannot shift a column: excluded rows never reach the kill line" {
  host "$(proc 31 "$T/t1" 10 /bin/cat '{"command": "", "command_line": ""}')" "$(proc 32 "$T/t1" 10)" \
    "$(proc 33 "$T/t1" 10 "$(printf 'a\tb\nc')" '{"command": ""}')"
  printf '31 1 31 0\n35 31 31 0\n' >"$BATS_TEST_TMPDIR/ps-snapshot"   # 31 has a child: excluded
  lstart 31 32 33
  run sweep --max-count 1
  [ "$status" -eq 3 ]
  f="$ST/orphans-20260927T120000Z.tsv"
  [ "$(awk -F'\t' 'NF != 8' "$f")" = "" ]
  [ "$(awk -F'\t' '$1 == 31 { print $7 "|" $8 }' "$f")" = "-|excluded=live-children cwd-under=$T" ]
  [ "$(awk -F'\t' '$1 == 33 { print $7 }' "$f")" = "a b c" ]
  run killcmd "$f"
  [ "$output" = "kill 32 33" ]
  # A hand-made file: an empty command field, a row short a field, an unknown evidence form.
  {
    printf '31\t1\t2026-09-27T11:00:00Z\tMon Sep 21 10:00:31 2026\t3600\t10\t\texcluded=live-session cwd-under=/x\n'
    printf '32\t1\t2026-09-27T11:00:00Z\tMon Sep 21 10:00:32 2026\t3600\t10\texcluded=live-children cwd-under=/x\n'
    printf '33\t1\t2026-09-27T11:00:00Z\tMon Sep 21 10:00:33 2026\t3600\t10\t/bin/cat\tsomething-else\n'
  } >"$BATS_TEST_TMPDIR/hand.tsv"
  run killcmd "$BATS_TEST_TMPDIR/hand.tsv"
  [ "$status" -eq 1 ]
  [ "$output" = "" ]
  run "$SCRIPTS/orphan-sweep.sh" kill --evidence "$BATS_TEST_TMPDIR/hand.tsv"
  [[ "$output" == *"malformed row 2 of $BATS_TEST_TMPDIR/hand.tsv dropped (7 fields)"* ]]
  [[ "$output" == *"malformed row 3 of $BATS_TEST_TMPDIR/hand.tsv dropped (8 fields)"* ]]
  [[ "$output" != *"row 1 "* ]]
}

@test "a hung spectra capabilities check is bounded too" {
  host "$(proc 11 "$T/t1" 1024)"
  mkdir -p "$BATS_TEST_TMPDIR/hang"
  printf '%s\n' '#!/bin/sh' '[ "$1" != capabilities ] || exec sleep 30' "exec \"$BATS_TEST_TMPDIR/bin/spectra\" \"\$@\"" >"$BATS_TEST_TMPDIR/hang/spectra"
  chmod +x "$BATS_TEST_TMPDIR/hang/spectra"
  SECONDS=0
  SPECTRA="$BATS_TEST_TMPDIR/hang/spectra" ORCHESTRATE_ORPHAN_TIMEOUT=2 run sweep --max-count 1
  took=$SECONDS
  [ "$status" -eq 1 ]
  [ "$output" = "host-orphans orphans=unknown" ]
  if [[ $- != *x* ]]; then [ "$took" -lt 10 ]; fi
}
