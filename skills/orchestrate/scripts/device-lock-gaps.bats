#!/usr/bin/env bats
# device-lock.sh paths the other suites do not reach: the lock path from --repo, --stale-hours, a
# guard left by a dead process (broken, the claim goes on), and a lock file that cannot be written
# (exit 3). The flock guard (#503): a SIGKILLed holder's flock frees at once, concurrent claimers,
# foreign releases, empty lock files, leftover guard dirs (live, reused, dead, pid-less), and no
# child keeps the flock.
# Run: bats scripts/device-lock-gaps.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  export ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state" ORCHESTRATE_NOW=1790510400
  unset ORCHESTRATE_DEVICE_LOCK_DIR
  L="$BATS_TEST_TMPDIR/locks/device.lock"; mkdir -p "${L%/*}"
}

dl() { run "$SCRIPTS/device-lock.sh" "$@"; }

@test "--repo puts the lock under that repo's state dir" {
  dl claim --name a --no-pid --repo o/r
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = claimed ]
  [ -f "$ORCHESTRATE_STATE_DIR/o__r/device.lock" ]
  dl status --repo o/r
  [[ "$output" == "held name=a pid=0 age=0 live=yes" ]]
}

@test "--stale-hours sets when an old lock may be taken over" {
  dl claim --name a --no-pid --path "$L"
  [ "$status" -eq 0 ]
  export ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 7200))
  dl claim --name b --no-pid --path "$L"
  [ "$status" -eq 3 ]
  [ "$output" = "held by a (pid 0, 7200s)" ]
  dl claim --name b --no-pid --path "$L" --stale-hours 1
  [ "$status" -eq 0 ]
  [ "$(awk 'NR == 1 { print $3 }' "$L")" = b ]
}

@test "a guard left by a dead process is broken and the claim goes on" {
  mkdir "$L.guard"; echo 2147483646 >"$L.guard/pid"
  dl claim --name a --no-pid --path "$L"
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = claimed ]
  [ ! -e "$L.guard" ]
}

@test "a lock file that cannot be written loses the race (exit 3)" {
  mkdir "$L"   # a directory where the lock file goes: the write fails
  dl claim --name a --no-pid --path "$L"
  [ "$status" -eq 3 ]
  [ "$output" = "lost the race for $L" ]
  [ ! -e "$L.guard" ]
}

# --- the flock guard (#503) ---------------------------------------------------------------------

# flock_free FILE: exit 0 when nobody holds a flock on FILE (taking and dropping it), 1 when held.
flock_free() { perl -MFcntl=:flock -e 'open(my $f, ">>", $ARGV[0]) or exit 2; flock($f, LOCK_EX|LOCK_NB) or exit 1' "$1"; }
# wait_file FILE: up to 5 s for FILE to be non-empty.
wait_file() { local i; for ((i = 0; i < 100; i++)); do [ -s "$1" ] && return 0; sleep 0.05; done; return 1; }

@test "a SIGKILLed holder's flock is free at once; it held the old guard in the old format" {
  BIN="$BATS_TEST_TMPDIR/bin"; mkdir -p "$BIN"
  # jq runs inside the guard (it parses the lock's ISO time): mark, then block there.
  printf '#!/usr/bin/env bash\necho $$ >"%s"\nexec /bin/sleep 30\n' "$BATS_TEST_TMPDIR/jq.pid" >"$BIN/jq"
  chmod +x "$BIN/jq"
  printf '2147483646 2026-01-01T00:00:00Z ghost\n' >"$L"
  PATH="$BIN:$PATH" "$SCRIPTS/device-lock.sh" claim --name a --no-pid --path "$L" >/dev/null 2>&1 &
  dlpid=$!
  wait_file "$BATS_TEST_TMPDIR/jq.pid"
  run flock_free "$L.flock"
  [ "$status" -eq 1 ]
  # An older copy reads guard/pid with cat and kill -0: a bare live pid.
  [ "$(cat "$L.guard/pid")" = "$dlpid" ]
  [ -s "$L.guard/start" ]
  kill -9 "$dlpid"
  wait "$dlpid" || true
  kill "$(cat "$BATS_TEST_TMPDIR/jq.pid")"
  run flock_free "$L.flock"
  [ "$status" -eq 0 ]
  # The killed run's guard directory is left, its pid dead: the next claim breaks it.
  [ -d "$L.guard" ]
  dl claim --name b --no-pid --path "$L"
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = claimed ]
  [ ! -e "$L.guard" ]
}

@test "three concurrent claimers never both win (20 rounds, a dead holder's lock and guard each time)" {
  D="$BATS_TEST_TMPDIR/race"; mkdir -p "$D"
  for r in $(seq 1 20); do
    printf '2147483646 %s ghost\n' "$ORCHESTRATE_NOW" >"$L"
    mkdir -p "$L.guard"; echo 2147483646 >"$L.guard/pid"
    pids=()
    for c in 1 2 3; do
      (rc=0; "$SCRIPTS/device-lock.sh" claim --name "c$c" --no-pid --path "$L" >"$D/out.$c" 2>&1 || rc=$?; echo "$rc" >"$D/rc.$c") &
      pids+=($!)
    done
    wait "${pids[@]}"
    won=0 winner=""
    for c in 1 2 3; do
      rc=$(cat "$D/rc.$c")
      if [ "$rc" -eq 0 ]; then won=$((won + 1)); winner=c$c; else [ "$rc" -eq 3 ] || { echo "round $r c$c: rc $rc $(cat "$D/out.$c")"; false; }; fi
    done
    [ "$won" -eq 1 ] || { echo "round $r: $won winners"; false; }
    [ "$(awk 'NR == 1 { print $3 }' "$L")" = "$winner" ]
    [ ! -e "$L.guard" ]
  done
}

@test "a release by another token, or by another name, never frees a claim" {
  out=$("$SCRIPTS/device-lock.sh" claim --name a --pid $$ --path "$L")
  ta=$(sed -n 's/^token //p' <<<"$out")
  dl release --token wrong --path "$L"
  [ "$output" = "token does not match the holder" ]
  dl release --name b --path "$L"
  [ "$output" = "not held by b" ]
  dl release --token "$ta" --path "$L"
  [ "$output" = released ]
  dl claim --name b --pid $$ --path "$L"
  [ "$status" -eq 0 ]
  before=$(cat "$L")
  # a's late release, with a's old token, and by a's name.
  dl release --token "$ta" --path "$L"
  [ "$output" = "token does not match the holder" ]
  dl release --name a --path "$L"
  [ "$output" = "not held by a" ]
  [ "$(cat "$L")" = "$before" ]
}

@test "an empty or partly written lock file is held while fresh, stale once its writer must be dead" {
  : >"$L"
  dl status --path "$L"
  [[ "$output" == "held name= pid= age="*" live=yes" ]]
  dl claim --name b --no-pid --path "$L"
  [ "$status" -eq 3 ]
  printf '4242' >"$L"   # cut off inside line 1
  dl claim --name b --no-pid --path "$L"
  [ "$status" -eq 3 ]
  [ "$(cat "$L")" = 4242 ]
  touch -t 202001010000 "$L"
  dl status --path "$L"
  [[ "$output" == *" live=no" ]]
  dl claim --name b --no-pid --path "$L"
  [ "$status" -eq 0 ]
  [ "$(awk 'NR == 1 { print $3 }' "$L")" = b ]
}

@test "an old guard with a live pid is waited on; with a reused pid or a dead one it is broken" {
  mkdir "$L.guard"; echo $$ >"$L.guard/pid"
  ORCHESTRATE_DEVICE_LOCK_WAIT=1 dl claim --name a --no-pid --path "$L"
  [ "$status" -eq 3 ]
  [[ "$output" == *"could not take $L.guard"* ]]
  [ "$(cat "$L.guard/pid")" = $$ ]
  [ ! -e "$L" ]
  # The holder finishes while a claim waits: the claim goes on.
  ( sleep 0.5; rm -f "$L.guard/pid"; rmdir "$L.guard" ) &
  helper=$!
  dl claim --name a --no-pid --path "$L"
  wait "$helper"
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = claimed ]
  # A live pid whose start time differs (PID reuse) is no holder.
  mkdir "$L.guard"; echo $$ >"$L.guard/pid"; echo "Mon Jan 1 00:00:00 1990" >"$L.guard/start"
  dl release --name a --path "$L"
  [ "$output" = released ]
  [ ! -e "$L.guard" ]
}

@test "a pid-less guard is waited on while fresh and broken once old" {
  mkdir "$L.guard"
  ORCHESTRATE_DEVICE_LOCK_WAIT=1 dl claim --name a --no-pid --path "$L"
  [ "$status" -eq 3 ]
  [ -d "$L.guard" ]
  touch -t 202001010000 "$L.guard"
  dl claim --name a --no-pid --path "$L"
  [ "$status" -eq 0 ]
  [ ! -e "$L.guard" ]
}

@test "no child of a claim, record or release keeps the flock" {
  BIN="$BATS_TEST_TMPDIR/bin"; mkdir -p "$BIN"
  # Each command the script runs leaves a background sleep behind that inherits its open fds.
  for c in ps od tr sed mkdir rmdir rm sleep jq mv; do
    real=$(command -v "$c")
    printf '#!/usr/bin/env bash\n/bin/sleep 30 </dev/null >/dev/null 2>&1 &\necho $! >>"%s"\nexec "%s" "$@"\n' \
      "$BATS_TEST_TMPDIR/sleepers" "$real" >"$BIN/$c"
    chmod +x "$BIN/$c"
  done
  # perl too (the link of the new lock, file ages), except the flock try itself, which must
  # inherit fd 9 to take the lock.
  real=$(command -v perl)
  cat >"$BIN/perl" <<EOF
#!/usr/bin/env bash
case " \$* " in
  *" -MFcntl=:flock "*) ;;
  *) /bin/sleep 30 </dev/null >/dev/null 2>&1 & echo \$! >>"$BATS_TEST_TMPDIR/sleepers" ;;
esac
exec "$real" "\$@"
EOF
  chmod +x "$BIN/perl"
  printf '2147483646 2026-01-01T00:00:00Z ghost\n' >"$L"
  out=$(PATH="$BIN:$PATH" "$SCRIPTS/device-lock.sh" claim --name a --pid $$ --path "$L")
  tok=$(sed -n 's/^token //p' <<<"$out")
  run flock_free "$L.flock"
  [ "$status" -eq 0 ]
  PATH="$BIN:$PATH" dl record --token "$tok" --device emulator-5554 --path "$L"
  [ "$output" = "recorded emulator-5554" ]
  run flock_free "$L.flock"
  [ "$status" -eq 0 ]
  PATH="$BIN:$PATH" dl release --token "$tok" --path "$L"
  [ "$output" = released ]
  run flock_free "$L.flock"
  [ "$status" -eq 0 ]
  [ -s "$BATS_TEST_TMPDIR/sleepers" ]
  kill $(cat "$BATS_TEST_TMPDIR/sleepers") 2>/dev/null || true
}
