#!/usr/bin/env bats
# device-lock.sh paths the other suites do not reach: the lock path from --repo, --stale-hours, a
# guard left by a dead process (broken, the claim goes on), and a lock file that cannot be written
# (exit 3). The flock guard (#503): a SIGKILLed holder's flock frees at once, concurrent claimers,
# foreign releases, empty lock files, leftover guard dirs (live, reused, dead, pid-less), and no
# child keeps the flock. Per-device locks (#563): disjoint claims, host versus device, status,
# dead-PID reclaim, record and release per lock. The split host claim (#626, #727).
# Run: bats scripts/device-lock-gaps.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  export ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state" ORCHESTRATE_NOW=1790510400
  unset ORCHESTRATE_DEVICE_LOCK_DIR
  L="$BATS_TEST_TMPDIR/locks/device.lock"; mkdir -p "${L%/*}"
}

dl() { run "$SCRIPTS/device-lock.sh" "$@"; }

@test "--repo puts the device locks under that repo's state dir, the host claim at the state root (#626)" {
  dl claim --name d --no-pid --device emulator-5554 --repo o/r
  [ "$status" -eq 0 ]
  [ -f "$ORCHESTRATE_STATE_DIR/o__r/device.lock.d/emulator-5554.lock" ]
  dl release --name d --repo o/r
  dl claim --name a --no-pid --repo o/r
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = claimed ]
  [ "$(awk 'NR == 1 { print $3 }' "$ORCHESTRATE_STATE_DIR/host-claim.lock")" = a ]
  dl status --repo o/r
  [[ "$output" == "held name=a pid=0 age=0 live=yes" ]]
  dl where --repo o/r
  [ "$output" = "path $ORCHESTRATE_STATE_DIR/o__r/device.lock"$'\n'"host $ORCHESTRATE_STATE_DIR/host-claim.lock" ]
  # A named dir keeps everything in it, the host claim included.
  dl where --state-dir "$BATS_TEST_TMPDIR/shared"
  [ "$output" = "path $BATS_TEST_TMPDIR/shared/device.lock"$'\n'"host $BATS_TEST_TMPDIR/shared/device.lock" ]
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
  [ "$output" = released ] || { echo "release said: $output"; false; }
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
  [ "$output" = released ] || { echo "release said: $output"; false; }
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
  [ "$output" = released ] || { echo "release said: $output"; false; }
  run flock_free "$L.flock"
  [ "$status" -eq 0 ]
  [ -s "$BATS_TEST_TMPDIR/sleepers" ]
  while read -r p; do kill "$p" 2>/dev/null || true; done <"$BATS_TEST_TMPDIR/sleepers"
}

# --- per-device locks (#563) --------------------------------------------------------------------

@test "claims on disjoint devices both hold; the same device is refused; check is per device" {
  dl claim --name lane-a --pid $$ --device emulator-5554 --state-dir "${L%/*}"
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = claimed ]
  dl claim --name lane-b --pid $$ --device 0D3C1E2A-1111-4222-8333-944455556666 --state-dir "${L%/*}"
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = claimed ]
  dl claim --name lane-c --pid $$ --device emulator-5556 --device emulator-5554 --state-dir "${L%/*}"
  [ "$status" -eq 3 ]
  [[ "$output" == "held by lane-a (pid $$, 0s) on device emulator-5554" ]]
  # All or none: the free device of the refused claim was not taken.
  [ ! -e "$L.d/emulator-5556.lock" ]
  dl check --name lane-b --device 0D3C1E2A-1111-4222-8333-944455556666 --state-dir "${L%/*}"
  [ "$status" -eq 0 ]
  dl check --name lane-b --device emulator-5554 --state-dir "${L%/*}"
  [ "$status" -eq 4 ]
  [ "$output" = "not owned: the lock is held by lane-a" ]
}

@test "a device id is written to a safe file name" {
  dl claim --name a --pid $$ --device '..' --device 'host:5555' --path "$L"
  [ "$status" -eq 0 ]
  [ -f "$L.d/%2E%2E.lock" ]
  [ -f "$L.d/host%3A5555.lock" ]
  dl status --path "$L"
  [[ "$output" == "held name=a pid=$$ age=0 live=yes devices=..,host:5555" ]]
}

@test "a host claim is refused while a device claim is live, and a device claim while a host claim is" {
  dl claim --name lane-a --pid $$ --device emulator-5554 --path "$L"
  [ "$status" -eq 0 ]
  dl claim --name measure --pid $$ --host --path "$L"
  [ "$status" -eq 3 ]
  [ "$output" = "held by lane-a (pid $$, 0s) on device emulator-5554: release the device claims first (device-lock.sh release --name lane-a)" ]
  # A claim with neither --device nor --host is a host claim.
  dl claim --name measure --pid $$ --path "$L"
  [ "$status" -eq 3 ]
  # The host lock file holds only the marker older copies read (#563), not measure's claim.
  [ "$(sed -n 1p "$L")" = "0 9999999999 per-device-locks" ]
  dl release --name lane-a --path "$L"
  [ "$output" = released ] || { echo "release said: $output"; false; }
  [ ! -e "$L" ]
  dl claim --name measure --pid $$ --host --path "$L"
  [ "$status" -eq 0 ]
  dl claim --name lane-b --pid $$ --device emulator-5556 --path "$L"
  [ "$status" -eq 3 ]
  [ "$output" = "held by measure (pid $$, 0s) for the whole host" ]
  [ ! -e "$L.d/emulator-5556.lock" ]
}

@test "status lists every holder with its age and devices" {
  dl status --path "$L"
  [ "$output" = free ]
  dl claim --name lane-a --no-pid --device emulator-5554 --device emulator-5556 --path "$L"
  [ "$status" -eq 0 ]
  ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 60)) dl claim --name lane-b --no-pid --device sim-1 --path "$L"
  [ "$status" -eq 0 ]
  ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 90)) dl status --path "$L"
  [ "${#lines[@]}" -eq 2 ]
  [[ " ${lines[*]} " == *" held name=lane-a pid=0 age=90 live=yes devices=emulator-5554,emulator-5556 "* ]]
  [[ " ${lines[*]} " == *" held name=lane-b pid=0 age=30 live=yes devices=sim-1 "* ]]
}

@test "a device lock whose holder died is reclaimed; release and record work per lock" {
  out=$( ("$SCRIPTS/device-lock.sh" claim --name lane-a --pid "$BASHPID" --device emulator-5554 --path "$L") )
  ta=$(sed -n 's/^token //p' <<<"$out")
  dl status --path "$L"
  [[ "$output" == "held name=lane-a pid="*" live=no devices=emulator-5554" ]]
  dl claim --name lane-b --pid $$ --device emulator-5554 --path "$L"
  [ "$status" -eq 0 ]
  tb=$(sed -n 's/^token //p' <<<"$output")
  dl release --token "$ta" --path "$L"
  [ "$output" = "not held by token" ]
  # record: a new device under the same name and token; one another live holder has is refused.
  dl claim --name lane-c --no-pid --device emulator-5558 --path "$L"
  [ "$status" -eq 0 ]
  dl record --token "$tb" --device emulator-5556 --path "$L"
  [ "$output" = "recorded emulator-5554,emulator-5556" ]
  [ "$(awk 'NR == 2 { print $1 }' "$L.d/emulator-5556.lock")" = "token=$tb" ]
  dl record --token "$tb" --device emulator-5558 --path "$L"
  [ "$status" -eq 3 ]
  dl check --token "$tb" --device emulator-5556 --path "$L"
  [ "$status" -eq 0 ]
  dl release --token "$tb" --path "$L"
  [ "$output" = released ] || { echo "release said: $output"; false; }
  dl status --path "$L"
  [ "$output" = "held name=lane-c pid=0 age=0 live=yes devices=emulator-5558" ]
  dl release --name lane-c --path "$L"
  [ "$output" = released ] || { echo "release said: $output"; false; }
  dl status --path "$L"
  [ "$output" = free ]
}

# --- older copies, rollback, usage errors (#563 review) -----------------------------------------

# testdata/pre563: device-lock.sh and its _lib.sh at 33fffac, the last version before per-device
# locks, checked in so this runs in CI's shallow clone too.
old_copy() {
  local o="$BATS_TEST_TMPDIR/old"
  mkdir -p "$o"
  cp "$SCRIPTS/testdata/pre563/device-lock.sh.txt" "$o/device-lock.sh"
  cp "$SCRIPTS/testdata/pre563/_lib.sh.txt" "$o/_lib.sh"
  chmod +x "$o/device-lock.sh"
}
old() { run "$BATS_TEST_TMPDIR/old/device-lock.sh" "$@"; }

@test "an older copy reads a live device lock as a live holder: its device and host claims wait for the release" {
  old_copy
  dl claim --name lane1 --pid $$ --device emulator-5554 --path "$L"
  [ "$status" -eq 0 ]
  old claim --name old --pid $$ --device emulator-5554 --path "$L"
  [ "$status" -eq 3 ]
  [[ "$output" == "held by per-device-locks (pid 0, "*"s)" ]]
  old claim --name old --pid $$ --path "$L"
  [ "$status" -eq 3 ]
  # Never stale to an older copy, whatever its --stale-hours, and never its check's holder.
  old claim --name old --pid $$ --device emulator-5554 --stale-hours 0 --path "$L"
  [ "$status" -eq 3 ]
  old check --name old --device emulator-5554 --path "$L"
  [ "$status" -eq 4 ]
  [ "$output" = "not owned: the lock is held by per-device-locks" ]
  # This copy: the marker is no holder.
  dl check --name lane1 --device emulator-5554 --path "$L"
  [ "$status" -eq 0 ]
  dl status --path "$L"
  [[ "$output" == "held name=lane1 pid=$$ age=0 live=yes devices=emulator-5554" ]]
  dl release --name lane1 --path "$L"
  [ "$output" = released ] || { echo "release said: $output"; false; }
  [ ! -e "$L" ]
  old claim --name old --pid $$ --device emulator-5554 --path "$L"
  [ "$status" -eq 0 ]
  old release --name old --path "$L"
  [ "$output" = released ] || { echo "release said: $output"; false; }
  old claim --name old --pid $$ --path "$L"
  [ "$status" -eq 0 ]
  # The reverse: the older copy's host claim refuses this copy's device claim.
  dl claim --name lane1 --pid $$ --device emulator-5554 --path "$L"
  [ "$status" -eq 3 ]
}

@test "the marker goes when the last device lock is released or reclaimed, and is put back when a host claim ends" {
  dl claim --name a --no-pid --device X --path "$L"
  dl claim --name b --no-pid --device Y --path "$L"
  dl release --name a --path "$L"
  [ "$(sed -n 1p "$L")" = "0 9999999999 per-device-locks" ]
  # b's lock goes stale; the next claim of this copy finds no live device lock and removes the marker.
  ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 40000)) dl claim --name c --no-pid --host --path "$L"
  [ "$status" -eq 0 ]
  [ "$(awk 'NR == 1 { print $3 }' "$L")" = c ]
  # Back at the first clock b's lock is live again: releasing the host claim puts the marker back.
  dl release --name c --path "$L"
  [ "$(sed -n 1p "$L")" = "0 9999999999 per-device-locks" ]
  dl release --name b --path "$L"
  [ ! -e "$L" ]
  dl claim --name per-device-locks --no-pid --device X --path "$L"
  [ "$status" -eq 2 ]
  [ "$output" = "device-lock.sh: --name per-device-locks is reserved" ]
}

@test "under /bin/bash (3.2), a claim whose first device lock cannot be written loses the race" {
  mkdir -p "$L.d/emulator-5554.lock"   # a directory where the lock file goes: the write fails
  run /bin/bash "$SCRIPTS/device-lock.sh" claim --name a --no-pid --device emulator-5554 --path "$L"
  [ "$status" -eq 3 ]
  [ "$output" = "lost the race for emulator-5554" ]
  [ ! -e "$L" ]
}

@test "a failed claim puts back the caller's own earlier lock on one of its devices" {
  dl claim --name a --pid $$ --device emulator-5554 --path "$L"
  t1=$(sed -n 's/^token //p' <<<"$output")
  before=$(cat "$L.d/emulator-5554.lock")
  mkdir -p "$L.d/emulator-5556.lock"
  run /bin/bash "$SCRIPTS/device-lock.sh" claim --name a --pid $$ --device emulator-5554 --device emulator-5556 --path "$L"
  [ "$status" -eq 3 ]
  [ "$output" = "lost the race for emulator-5556" ]
  [ "$(cat "$L.d/emulator-5554.lock")" = "$before" ]
  dl check --token "$t1" --device emulator-5554 --path "$L"
  [ "$status" -eq 0 ]
  run ls "$L.d"
  [ "$output" = "$(printf '%s\n' emulator-5554.lock emulator-5556.lock)" ]
  [ "$(sed -n 1p "$L")" = "0 9999999999 per-device-locks" ]
}

@test "ids that differ only in case, or too long for a file name, are usage errors; one given twice counts once" {
  dl claim --name a --no-pid --device Pixel --device pixel --path "$L"
  [ "$status" -eq 2 ]
  [ "$output" = "device-lock.sh: --device pixel and another --device differ only in case (one lock file on a case-insensitive disk)" ]
  [ ! -e "$L.d" ]
  long=$(printf 'a%.0s' {1..226})
  dl claim --name a --no-pid --device "$long" --path "$L"
  [ "$status" -eq 2 ]
  [ "$output" = "device-lock.sh: --device too long for a lock file name (226 bytes encoded, at most 225): $long" ]
  # Each . is written %2E: 76 dots encode to 228 bytes.
  dl claim --name a --no-pid --device "$(printf '.%.0s' {1..76})" --path "$L"
  [ "$status" -eq 2 ]
  # status lists device locks in glob order, which follows the locale: lower-case ids sort the
  # same in every locale.
  dl claim --name a --no-pid --device "${long:1}" --device pixel --device pixel --path "$L"
  [ "$status" -eq 0 ]
  dl status --path "$L"
  [ "$output" = "held name=a pid=0 age=0 live=yes devices=${long:1},pixel" ]
}

@test "record is all or none: a device another holder has, or one that cannot be written, adds none" {
  dl claim --name a --no-pid --device emulator-5554 --path "$L"
  t=$(sed -n 's/^token //p' <<<"$output")
  dl claim --name b --no-pid --device emulator-5558 --path "$L"
  dl record --token "$t" --device emulator-5556 --device emulator-5558 --path "$L"
  [ "$status" -eq 3 ]
  [ "$output" = "held by b (pid 0, 0s) on device emulator-5558" ]
  [ ! -e "$L.d/emulator-5556.lock" ]
  mkdir -p "$L.d/emulator-5560.lock"
  run /bin/bash "$SCRIPTS/device-lock.sh" record --token "$t" --device emulator-5556 --device emulator-5560 --path "$L"
  [ "$status" -eq 3 ]
  [ "$output" = "lost the race for emulator-5560" ]
  [ ! -e "$L.d/emulator-5556.lock" ]
  dl check --token "$t" --device emulator-5554 --path "$L"
  [ "$status" -eq 0 ]
}

# --- follow-ups (#616) --------------------------------------------------------------------------

@test "status --host lists only the whole-host claim; --host is for claim and status" {
  dl claim --name lane-a --pid $$ --device emulator-5554 --path "$L"
  dl status --host --path "$L"
  [ "$output" = free ]
  dl release --name lane-a --path "$L"
  dl claim --name lane-a --pid $$ --host --device emulator-5554 --path "$L"
  [ "$status" -eq 0 ]
  dl status --host --path "$L"
  [ "$output" = "held name=lane-a pid=$$ age=0 live=yes devices=emulator-5554" ]
  dl release --host --name lane-a --path "$L"
  [ "$status" -eq 2 ]
  [ "$output" = "device-lock.sh: --host is for claim and status" ]
}

@test "status and check remove a marker no live device lock stands for; a busy guard leaves a line saying how" {
  old_copy
  ( "$SCRIPTS/device-lock.sh" claim --name lane-a --pid "$BASHPID" --device emulator-5554 --path "$L" >/dev/null )
  [ "$(sed -n 1p "$L")" = "0 9999999999 per-device-locks" ]
  old claim --name old --pid $$ --path "$L"
  [ "$status" -eq 3 ]
  # The guard is busy: status cannot remove the marker, so it names it and how to clear it.
  mkdir "$L.guard"; echo $$ >"$L.guard/pid"
  dl status --path "$L"
  [[ "${lines[1]}" == "held name=lane-a pid="*" live=no devices=emulator-5554" ]]
  [ "${lines[0]}" = "marker per-device-locks (or a copy of a host claim) at $L with no live claim it stands for: older copies are refused until it goes; clear it with device-lock.sh release --name <any name>" ]
  [ "$(sed -n 1p "$L")" = "0 9999999999 per-device-locks" ]
  rm -f "$L.guard/pid"; rmdir "$L.guard"
  dl status --path "$L"
  [ "$status" -eq 0 ]
  [[ "$output" == "held name=lane-a pid="*" live=no devices=emulator-5554" ]]
  [ ! -e "$L" ]
  [ ! -e "$L.guard" ]
  old claim --name old --pid $$ --path "$L"
  [ "$status" -eq 0 ]
  old release --name old --path "$L"
  # check removes it too.
  ( "$SCRIPTS/device-lock.sh" claim --name lane-b --pid "$BASHPID" --device emulator-5556 --path "$L" >/dev/null )
  [ -e "$L" ]
  dl check --name lane-b --device emulator-5556 --path "$L"
  [ "$status" -eq 4 ]
  [ ! -e "$L" ]
  # A live device lock keeps the marker, and status does not list it.
  dl claim --name lane-c --pid $$ --device emulator-5558 --path "$L"
  dl status --path "$L"
  [[ "$output" != *marker* ]]
  [ "$(sed -n 1p "$L")" = "0 9999999999 per-device-locks" ]
}

@test "a guarded run removes a .lock.old.<pid> whose pid is dead, not one whose pid is alive" {
  mkdir -p "$L.d"
  echo old >"$L.d/emulator-5554.lock.old.2147483646"
  echo old >"$L.d/emulator-5556.lock.old.$$"
  dl status --path "$L"
  [ -e "$L.d/emulator-5554.lock.old.2147483646" ]
  dl release --name nobody --path "$L"
  [ "$output" = "not held by nobody" ]
  [ ! -e "$L.d/emulator-5554.lock.old.2147483646" ]
  [ -e "$L.d/emulator-5556.lock.old.$$" ]
}

@test "record of an id that differs only in case from the claim's device is a usage error" {
  dl claim --name a --pid $$ --device Pixel --path "$L"
  t=$(sed -n 's/^token //p' <<<"$output")
  dl record --token "$t" --device pixel --path "$L"
  [ "$status" -eq 2 ]
  [ "$output" = "device-lock.sh: --device pixel differs only in case from a device of this claim (recorded: Pixel; one lock file on a case-insensitive disk)" ]
  run ls "$L.d"
  [ "$output" = Pixel.lock ]
  dl record --token "$t" --device Pixel --device sim-1 --path "$L"
  [ "$output" = "recorded Pixel,sim-1" ]
  dl check --token "$t" --device Pixel --path "$L"
  [ "$status" -eq 0 ]
}

@test "a host claim is refused beside any live device lock, the caller's own too" {
  dl claim --name lane-a --pid $$ --device emulator-5554 --path "$L"
  dl claim --name lane-a --pid $$ --host --path "$L"
  [ "$status" -eq 3 ]
  [ "$output" = "held by lane-a (pid $$, 0s) on device emulator-5554: release the device claims first (device-lock.sh release --name lane-a)" ]
  [ "$(sed -n 1p "$L")" = "0 9999999999 per-device-locks" ]
  dl release --name lane-a --path "$L"
  dl claim --name lane-a --pid $$ --host --path "$L"
  [ "$status" -eq 0 ]
}

@test "a device claim under the caller's own live host claim records the device there, as record does (#616)" {
  # The briefs' flow: a bare claim (a host claim), then the device named in a claim of its own.
  dl claim --name lane-a --pid $$ --path "$L"
  [ "$status" -eq 0 ]
  t=$(sed -n 's/^token //p' <<<"$output")
  dl claim --name lane-a --pid $$ --device emulator-5554 --path "$L"
  [ "$status" -eq 0 ]
  [ "$output" = "claimed"$'\n'"token $t" ]
  [ "$(sed -n 3p "$L")" = devices=emulator-5554 ]
  [ ! -e "$L.d/emulator-5554.lock" ]
  dl claim --name lane-a --no-pid --device emulator-5554 --device sim-1 --path "$L"
  [ "$output" = "claimed"$'\n'"token $t" ]
  dl record --token "$t" --device sim-2 --path "$L"
  [ "$output" = "recorded emulator-5554,sim-1,sim-2" ]
  dl check --name lane-a --device sim-1 --path "$L"
  [ "$status" -eq 0 ]
  # Another name's device claim is still refused, and the host claim's release drops every device.
  dl claim --name lane-b --pid $$ --device sim-3 --path "$L"
  [ "$status" -eq 3 ]
  [ "$output" = "held by lane-a (pid $$, 0s) for the whole host" ]
  dl release --token "$t" --path "$L"
  [ "$output" = released ] || { echo "release said: $output"; false; }
  dl status --path "$L"
  [ "$output" = free ]
}

@test "an older copy cannot take the host once a host claimer's PID dies while a device lock is live" {
  old_copy
  dl claim --name lane-a --pid $$ --device emulator-5554 --path "$L"
  [ "$status" -eq 0 ]
  # The same name's host claim, from a shell that then dies, is refused: the marker stays.
  ( "$SCRIPTS/device-lock.sh" claim --name lane-a --pid "$BASHPID" --host --path "$L" >/dev/null || true )
  [ "$(sed -n 1p "$L")" = "0 9999999999 per-device-locks" ]
  old claim --name old --pid $$ --path "$L"
  [ "$status" -eq 3 ]
  [[ "$output" == "held by per-device-locks (pid 0, "*"s)" ]]
  old claim --name old --pid $$ --device emulator-5556 --path "$L"
  [ "$status" -eq 3 ]
  dl check --name lane-a --device emulator-5554 --path "$L"
  [ "$status" -eq 0 ]
}

# --- one host claim for the whole host (#626) ---------------------------------------------------

# repo_dir DIR SLUG...: a checkout at DIR with one github.com remote per SLUG.
repo_dir() {
  local d=$1 i=0 s
  shift
  git init -q "$d"
  for s in "$@"; do git -C "$d" remote add "r$i" "https://github.com/$s.git"; i=$((i + 1)); done
}

@test "a host claim made in one repo's checkout (or none) is seen from another repo's: claims and status (#626)" {
  A="$BATS_TEST_TMPDIR/a" B="$BATS_TEST_TMPDIR/b" N="$BATS_TEST_TMPDIR/none"
  repo_dir "$A" o/a; repo_dir "$B" o/b; mkdir -p "$N"
  cd "$A"
  dl claim --name measure --no-pid --host
  [ "$status" -eq 0 ]
  cd "$B"
  dl status --host
  [[ "$output" == "held name=measure pid=0 age="*" live=yes" ]]
  dl claim --name lane-b --no-pid --device emulator-5554
  [ "$status" -eq 3 ]
  [[ "$output" == "held by measure (pid 0, "*"s) for the whole host" ]]
  dl check --name measure --device emulator-5554
  [ "$status" -eq 4 ]
  cd "$N"
  dl status --host
  [[ "$output" == "held name=measure pid=0 age="*" live=yes" ]]
  dl release --name measure
  [ "$output" = released ] || { echo "release said: $output"; false; }
  dl status --host
  [ "$output" = free ]
  # The other way: a device lock in repo B keeps a host claim made from repo A (or none) out.
  cd "$B"
  dl claim --name lane-b --no-pid --device emulator-5554
  [ "$status" -eq 0 ]
  cd "$A"
  dl claim --name measure --no-pid --host
  [ "$status" -eq 3 ]
  [[ "$output" == "held by lane-b (pid 0, "*"s) on device emulator-5554 in $ORCHESTRATE_STATE_DIR/o__b: release the device claims first"* ]]
  cd "$N"
  dl claim --name measure --no-pid --host
  [ "$status" -eq 3 ]
  [ ! -e "$ORCHESTRATE_STATE_DIR/host-claim.lock" ]
}

@test "a checkout whose repo cannot be read warns and names the file it falls back to (#626)" {
  A="$BATS_TEST_TMPDIR/two"
  repo_dir "$A" o/a o/a-fork
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  printf '#!/bin/sh\necho "gh offline" >&2\nexit 1\n' >"$BATS_TEST_TMPDIR/bin/gh"; chmod +x "$BATS_TEST_TMPDIR/bin/gh"
  cd "$A"
  PATH="$BATS_TEST_TMPDIR/bin:$PATH" dl status
  [ "$status" -eq 0 ]
  [[ "$output" == *"device-lock.sh: warning: could not read this checkout's repository"*"using $ORCHESTRATE_STATE_DIR/device.lock for device locks"* ]]
  # Outside any checkout the fallback is the documented path: no warning.
  mkdir -p "$BATS_TEST_TMPDIR/none"; cd "$BATS_TEST_TMPDIR/none"
  PATH="$BATS_TEST_TMPDIR/bin:$PATH" dl status
  [ "$output" = free ]
}

@test "an older copy in the claimant's repo takes no device while the host claim is in its own file (#626)" {
  old_copy
  dl claim --name measure --no-pid --host --repo o/a
  [ "$status" -eq 0 ]
  # <path> holds a copy of the host claim: an older copy reads it as the live holder.
  [ "$(sed -n 1p "$ORCHESTRATE_STATE_DIR/o__a/device.lock")" = "$(sed -n 1p "$ORCHESTRATE_STATE_DIR/host-claim.lock")" ]
  [ "$(tail -n 1 "$ORCHESTRATE_STATE_DIR/o__a/device.lock")" = copy=host-claim ]
  old claim --name old --pid $$ --device emulator-5554 --repo o/a
  [ "$status" -eq 3 ]
  [[ "$output" == "held by measure (pid 0, "*"s)" ]]
  old claim --name old --pid $$ --repo o/a
  [ "$status" -eq 3 ]
  # status and check leave the copy while the host claim is live, and list it once; the release
  # removes it.
  dl status --repo o/a
  [[ "$output" == "held name=measure pid=0 age="*" live=yes" ]]
  [ -e "$ORCHESTRATE_STATE_DIR/o__a/device.lock" ]
  dl release --name measure --repo o/a
  [ "$output" = released ] || { echo "release said: $output"; false; }
  [ ! -e "$ORCHESTRATE_STATE_DIR/o__a/device.lock" ]
  old claim --name old --pid $$ --device emulator-5554 --repo o/a
  [ "$status" -eq 0 ]
}

# pre626 DIR: the copy at 08a4ab7 (main before #626) in DIR.
pre626() {
  mkdir -p "$1"
  cp "$SCRIPTS/testdata/pre626/device-lock.sh.txt" "$1/device-lock.sh"
  cp "$SCRIPTS/testdata/pre626/_lib.sh.txt" "$1/_lib.sh"
  chmod +x "$1/device-lock.sh"
}

@test "the copy before #626, in the claimant's repo, sees the live host claim: no device, no host, status held (#626)" {
  P="$BATS_TEST_TMPDIR/pre626"; pre626 "$P"
  dl claim --name measure --no-pid --host --device emulator-5556 --repo o/a
  [ "$status" -eq 0 ]
  tok=$(sed -n 's/^token //p' <<<"$output")
  run "$P/device-lock.sh" claim --name lane --pid $$ --device emulator-5554 --repo o/a
  [ "$status" -eq 3 ]
  [[ "$output" == "held by measure (pid 0, "*"s) for the whole host" ]]
  run "$P/device-lock.sh" claim --name other --pid $$ --host --repo o/a
  [ "$status" -eq 3 ]
  run "$P/device-lock.sh" status --host --repo o/a
  [[ "$output" == "held name=measure pid=0 age="*" live=yes devices=emulator-5556" ]]
  # A device recorded later reaches the copy too; the owner's check passes in the older copy.
  dl record --token "$tok" --device emulator-5558 --repo o/a
  [ "$output" = "recorded emulator-5556,emulator-5558" ]
  run "$P/device-lock.sh" check --token "$tok" --device emulator-5558 --repo o/a
  [ "$status" -eq 0 ]
  # A run of this copy in another repo under the claim leaves a copy there too; the release, made
  # from a third place, removes every copy of it.
  dl status --repo o/b
  dl claim --name lane-b --no-pid --device emulator-5554 --repo o/b
  [ "$status" -eq 3 ]
  [ "$(tail -n 1 "$ORCHESTRATE_STATE_DIR/o__b/device.lock")" = copy=host-claim ]
  dl release --token "$tok"
  [ "$output" = released ] || { echo "release said: $output"; false; }
  [ ! -e "$ORCHESTRATE_STATE_DIR/o__a/device.lock" ]
  [ ! -e "$ORCHESTRATE_STATE_DIR/o__b/device.lock" ]
  run "$P/device-lock.sh" claim --name lane --pid $$ --device emulator-5554 --repo o/a
  [ "$status" -eq 0 ]
}

@test "a caller naming a repo's own lock file sees the host claim, and leaves its copy (#626)" {
  dl claim --name measure --no-pid --host --repo o/a
  [ "$status" -eq 0 ]
  dl claim --name lane --pid $$ --device emulator-5554 --path "$ORCHESTRATE_STATE_DIR/o__a/device.lock"
  [ "$status" -eq 3 ]
  [[ "$output" == "held by measure (pid 0, "*"s) for the whole host" ]]
  dl status --name travel --state-dir "$ORCHESTRATE_STATE_DIR/o__a"
  [[ "$output" == "held name=measure pid=0 age="*" live=yes" ]]
  [ "$(tail -n 1 "$ORCHESTRATE_STATE_DIR/o__a/device.lock")" = copy=host-claim ]
  dl claim --name lane --pid $$ --device emulator-5554 --state-dir "$ORCHESTRATE_STATE_DIR/o__b/"
  [ "$status" -eq 3 ]
  dl where --path "$ORCHESTRATE_STATE_DIR/o__a/device.lock"
  [ "$output" = "path $ORCHESTRATE_STATE_DIR/o__a/device.lock"$'\n'"host $ORCHESTRATE_STATE_DIR/host-claim.lock" ]
  dl release --name measure --path "$ORCHESTRATE_STATE_DIR/device.lock"
  [ "$output" = released ] || { echo "release said: $output"; false; }
  [ ! -e "$ORCHESTRATE_STATE_DIR/host-claim.lock" ]
  [ ! -e "$ORCHESTRATE_STATE_DIR/o__a/device.lock" ]
}

@test "status naming a repo's lock file in a dir not created yet sees the host claim, and creates nothing (#727)" {
  dl claim --name measure --no-pid --host --repo o/a
  [ "$status" -eq 0 ]
  dl status --host --path "$ORCHESTRATE_STATE_DIR/o__c/device.lock"
  [[ "$output" == "held name=measure pid=0 age="*" live=yes" ]]
  dl status --path "$ORCHESTRATE_STATE_DIR/o__c/device.lock"
  [[ "$output" == "held name=measure pid=0 age="*" live=yes" ]]
  [ ! -e "$ORCHESTRATE_STATE_DIR/o__c" ]
  dl where --path "$ORCHESTRATE_STATE_DIR/o__c/device.lock"
  [ "$output" = "path $ORCHESTRATE_STATE_DIR/o__c/device.lock"$'\n'"host $ORCHESTRATE_STATE_DIR/host-claim.lock" ]
  [ ! -e "$ORCHESTRATE_STATE_DIR/o__c" ]
}

# race_stubs: put rm and older in $BATS_TEST_TMPDIR/bin. rm runs RACE_ON (older or swap) once,
# just before the release unlinks $RACE_B, then the real rm. older TRIES: an older copy of the
# script in $RACE_B's repo taking its guard by mkdir (TRIES times, 50 ms apart) and putting its
# new lock (pid $RACE_PID, token newtok) where the copy was; it writes $RACE_DIR/done after.
# swap: an older copy that broke the guard and took it (rm -rf, mkdir, its pid) mid-drop.
race_stubs() {
  local bin="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$bin"
  printf '%s\n' '#!/usr/bin/env bash' \
    'if [[ "${2:-}" == "$RACE_B" ]] && mkdir "$RACE_DIR/seen" 2>/dev/null; then' \
    '  if [[ "$RACE_ON" == swap ]]; then' \
    '    "$RACE_RM" -f "$RACE_B.guard/start"' \
    '    printf "%s\n" "$RACE_PID" >"$RACE_B.guard/pid"' \
    '  else' \
    '    "${0%/*}/older" 1 || { "${0%/*}/older" 100 >/dev/null 2>&1 9>&- & }' \
    '  fi' \
    'fi' \
    'exec "$RACE_RM" "$@"' >"$bin/rm"
  printf '%s\n' '#!/usr/bin/env bash' \
    'for ((i = 0; i < $1; i++)); do' \
    '  if mkdir "$RACE_B.guard" 2>/dev/null; then' \
    '    printf "%s 2026-09-28T00:00:00Z old\ntoken=newtok start=\n" "$RACE_PID" >"$RACE_B"' \
    '    rmdir "$RACE_B.guard"' \
    '    echo done >"$RACE_DIR/done"' \
    '    exit 0' \
    '  fi' \
    '  sleep 0.05' \
    'done' \
    'exit 1' >"$bin/older"
  chmod +x "$bin/rm" "$bin/older"
  RACE_RM=$(command -v rm)
  RACE_DIR="$BATS_TEST_TMPDIR/race"
  mkdir -p "$RACE_DIR"
  export RACE_RM RACE_DIR RACE_PID=$$
}

@test "a release leaves an older copy's lock put in place of its copy mid-release, and a copy under a busy guard (#727)" {
  dl claim --name measure --no-pid --host --repo o/a
  [ "$status" -eq 0 ]
  tok=$(sed -n 's/^token //p' <<<"$output")
  dl claim --name lane-b --no-pid --device emulator-5554 --repo o/b
  [ "$status" -eq 3 ]
  dl claim --name lane-c --no-pid --device emulator-5554 --repo o/c
  [ "$status" -eq 3 ]
  B="$ORCHESTRATE_STATE_DIR/o__b/device.lock" C="$ORCHESTRATE_STATE_DIR/o__c/device.lock"
  [ "$(tail -n 1 "$B")" = copy=host-claim ]
  [ "$(tail -n 1 "$C")" = copy=host-claim ]
  # In o__b, an older copy replaces the copy just as the release removes it: it waits for o__b's
  # guard while the release holds it, so its new lock lands after. o__c's guard is held by a live
  # older copy.
  race_stubs
  export RACE_B="$B" RACE_ON=older
  mkdir "$C.guard"
  printf '%s\n' "$$" >"$C.guard/pid"
  PATH="$BATS_TEST_TMPDIR/bin:$PATH" dl release --token "$tok"
  [ "$output" = released ] || { echo "release said: $output"; false; }
  wait_file "$RACE_DIR/done"
  [ "$(sed -n 2p "$B")" = "token=newtok start=" ]
  [ -e "$C" ]
  [ "$(cat "$C.guard/pid")" = "$$" ]
  [ ! -e "$B.guard" ]
  # Once the guard is free, that repo's next status removes the leftover copy.
  rm "$C.guard/pid"
  rmdir "$C.guard"
  dl status --repo o/c
  [ "$output" = free ]
  [ ! -e "$C" ]
}

@test "a release gives back another repo's guard only while it is still its own (#727)" {
  dl claim --name measure --no-pid --host --repo o/a
  [ "$status" -eq 0 ]
  tok=$(sed -n 's/^token //p' <<<"$output")
  dl claim --name lane-b --no-pid --device emulator-5554 --repo o/b
  [ "$status" -eq 3 ]
  B="$ORCHESTRATE_STATE_DIR/o__b/device.lock"
  [ "$(tail -n 1 "$B")" = copy=host-claim ]
  # Mid-drop, an older copy breaks o__b's guard and takes it: the release leaves it to that copy.
  race_stubs
  export RACE_B="$B" RACE_ON=swap
  PATH="$BATS_TEST_TMPDIR/bin:$PATH" dl release --token "$tok"
  [ "$output" = released ] || { echo "release said: $output"; false; }
  [ -d "$RACE_DIR/seen" ]
  [ "$(cat "$B.guard/pid")" = "$$" ]
  [ ! -e "$B.guard/start" ]
}
