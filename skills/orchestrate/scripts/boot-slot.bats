#!/usr/bin/env bats
# boot-slot.sh (#314): device boots go one at a time, only while the 1-minute load is below
# F x CPUs, and the slot is kept for a settle time. The load comes from a stubbed host-load.sh
# (ORCHESTRATE_SCRIPTS_DIR) that reads a file, so a test can lower it. Run: bats boot-slot.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  ROOT="$(cd "$SCRIPTS/../../.." && pwd)"
  T=$BATS_TEST_TMPDIR
  mkdir -p "$T/stubs"
  # The device lock (#616) lives under the test's own dir, never the real state dir.
  export ORCHESTRATE_SLOT_DIR="$T/slots" SLOT_POLL=0.05 ORCHESTRATE_SCRIPTS_DIR="$T/stubs" LOADF="$T/load" ORCHESTRATE_DEVICE_LOCK_DIR="$T/locks"
  unset ORCHESTRATE_BOOT_LOAD_FACTOR ORCHESTRATE_BOOT_SETTLE ORCHESTRATE_BOOT_WAIT ORCHESTRATE_BOOT_SLOT_HELD ORCHESTRATE_BOOT_SLOT_HOLDER ORCHESTRATE_DEVICE_LOCK_NAME
  # host-load.sh's rows, with the load read from a file at each call; exit 3 (HOLD) when it is high.
  cat >"$T/stubs/host-load.sh" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$LOADF.calls"
l=$(cat "$LOADF" 2>/dev/null || true)
[[ "$l" != unreadable ]] || exit 1
printf 'verdict\tADMIT\tok\nload\t%s\t16 CPUs, limit 24.0\n' "$l"
# Device rows from $LOADF.devices ("<booted> <recent>") and $LOADF.own (this lane's booted count).
if [[ -f "$LOADF.devices" ]]; then read -r b r <"$LOADF.devices"; printf 'devices\t%s\t%s\t300\n' "$b" "$r"; fi
if [[ -f "$LOADF.own" ]]; then printf 'devices-root\t/wt/lane\t%s\t0\n' "$(cat "$LOADF.own")"; fi
awk -v l="$l" 'BEGIN { exit (l + 0 >= 24) ? 3 : 0 }'
STUB
  chmod +x "$T/stubs/host-load.sh"
  echo 5.20 >"$LOADF"
  echo "0 0" >"$LOADF.devices"   # no devices booted
}

boot() { "$SCRIPTS/boot-slot.sh" --settle 0 "$@"; }
holders() { find "$ORCHESTRATE_SLOT_DIR/boot" -name holder 2>/dev/null | wc -l | tr -d ' '; }
held() { echo "while [ ! -e '$T/release-$1' ]; do sleep 0.05; done"; }
release() { touch "$T/release-$1"; }
await() { local _; for _ in $(seq 1 200); do eval "$1" && return 0; sleep 0.05; done; echo "timed out: $1"; return 1; }
# put FILE TEXT: replace FILE in one rename. A boot polling it in the background must never read
# it half-written: `>` truncates first, and an empty load is unreadable, exit 3 (#602).
put() { printf '%s\n' "$2" >"$1.tmp" && mv "$1.tmp" "$1"; }
teardown() { release a; release b; }

@test "a boot runs when the load is below the limit, passes its exit code and frees the slot" {
  run boot -- bash -c 'echo booted'
  [ "$status" -eq 0 ]
  [ "$output" = booted ]
  run boot -- bash -c 'exit 7'
  [ "$status" -eq 7 ]
  [ "$(holders)" -eq 0 ]
  # Only the load and device rows are asked for (no process tables), for this lane's worktree.
  [[ "$(sort -u "$LOADF.calls")" == "--top 0"* ]]
}

@test "boots go one at a time; the second waits for the first" {
  L="$T/order"
  boot -- bash -c "echo a-start >>'$L'; $(held a); echo a-end >>'$L'" &
  await '[ -s "$L" ]'
  boot -- bash -c "echo b-start >>'$L'; echo b-end >>'$L'" &
  sleep 0.3   # time for the second to start, if it did not wait
  [ "$(cat "$L")" = a-start ]
  [ "$(holders)" -eq 1 ]
  release a
  wait
  [ "$(tr '\n' ' ' <"$L")" = "a-start a-end b-start b-end " ]
  [ "$(holders)" -eq 0 ]
}

@test "a boot waits for the load to fall below F x CPUs, and gives up with exit 75" {
  echo 235.00 >"$LOADF"          # the incident: 235 on 16 CPUs, limit 48
  boot -- bash -c "echo booted >'$T/out'" 2>"$T/err" &
  pid=$!
  await 'grep -c "waiting for the load to fall (235.00, limit 48.0)" "$T/err" >/dev/null'
  [ ! -e "$T/out" ]
  put "$LOADF" 47.90
  rc=0; wait "$pid" || rc=$?
  [ "$rc" -eq 0 ]
  [ "$(cat "$T/out")" = booted ]
  # At the limit is not below it; a lower factor moves the limit.
  echo 48.00 >"$LOADF"
  run boot --wait 0 -- true
  [ "$status" -eq 75 ]
  [[ "$output" == *"still waiting for the load to fall (48.00, limit 48.0) after 0s"* ]]
  echo 20.00 >"$LOADF"
  run boot --wait 0 --load-factor 1 -- true
  [ "$status" -eq 75 ]
  ORCHESTRATE_BOOT_LOAD_FACTOR=1.5 run boot --wait 0 -- bash -c 'echo ok'
  [ "$output" = ok ]
  [ "$(holders)" -eq 0 ]
}

@test "a busy slot past --wait is exit 75; an unreadable load is exit 3, never a blind boot" {
  boot -- bash -c "$(held a)" &
  await '[ "$(holders)" = 1 ]'
  run boot --wait 0 -- true
  [ "$status" -eq 75 ]
  [[ "$output" == *"another boot holds the slot"* ]]
  release a
  wait
  echo unreadable >"$LOADF"
  run boot -- bash -c "echo booted >'$T/out'"
  [ "$status" -eq 3 ]
  [[ "$output" == *"could not be read"* ]]
  [ ! -e "$T/out" ]
  echo "" >"$LOADF"
  run boot -- true
  [ "$status" -eq 3 ]
  [ "$(holders)" -eq 0 ]
}

@test "the slot is kept for the settle time after a boot that succeeded, not after one that failed" {
  boot() { "$SCRIPTS/boot-slot.sh" "$@"; }
  s=$(date +%s)
  run boot --settle 2 -- true
  [ "$status" -eq 0 ]
  [ $(($(date +%s) - s)) -ge 2 ]
  s=$(date +%s)
  ORCHESTRATE_BOOT_SETTLE=30 run boot -- false
  [ "$status" -eq 1 ]
  [ $(($(date +%s) - s)) -lt 10 ]
}

@test "a nested boot-slot runs in the slot already held; a stale marker does not" {
  B="$SCRIPTS/boot-slot.sh"
  run boot -- "$B" --settle 0 --wait 0 -- bash -c 'echo inner'
  [ "$status" -eq 0 ]
  [[ "$output" == *inner* && "$output" == *"already inside a boot slot"* ]]
  # Another process's slot: the marker names a PID that does not hold it.
  boot -- bash -c "$(held a)" &
  await '[ "$(holders)" = 1 ]'
  ORCHESTRATE_BOOT_SLOT_HELD="$ORCHESTRATE_SLOT_DIR/boot/slot-1" ORCHESTRATE_BOOT_SLOT_HOLDER=$$ run boot --wait 0 -- true
  [ "$status" -eq 75 ]
  release a
  wait
}

@test "a boot waits while too many devices are booted or booted recently, and names a lane's own device (#334)" {
  # A spectra too old to count devices is named, and the gate is the load alone.
  rm "$LOADF.devices"
  run boot -- bash -c 'echo booted'
  [ "$status" -eq 0 ]
  [[ "$output" == *"spectra reports no device counts"* ]]
  # The host has 4 devices booted (the default max): wait, then go once one is shut down.
  echo "4 0" >"$LOADF.devices"
  boot -- bash -c "echo booted >'$T/out'" 2>"$T/err" &
  pid=$!
  await 'grep -c "waiting for a device to shut down (4 booted, max 4)" "$T/err" >/dev/null'
  [ ! -e "$T/out" ]
  put "$LOADF.devices" "3 0"
  rc=0; wait "$pid" || rc=$?
  [ "$rc" -eq 0 ]
  [ "$(cat "$T/out")" = booted ]
  # Three boots in the window (the default max): wait; --max-boots raises it.
  echo "1 3" >"$LOADF.devices"
  run boot --wait 0 -- true
  [ "$status" -eq 75 ]
  [[ "$output" == *"still waiting for recent boots to settle (3 in 300s, max 3) after 0s"* ]]
  run boot --wait 0 --max-boots 4 -- true
  [ "$status" -eq 0 ]
  ORCHESTRATE_BOOT_MAX_BOOTED=1 run boot --wait 0 --max-boots 9 -- true
  [ "$status" -eq 75 ]
  # This lane already has a device booted: said once, and it does not block the boot.
  echo "1 0" >"$LOADF.devices"; echo 1 >"$LOADF.own"
  run boot -- bash -c 'echo booted'
  [ "$status" -eq 0 ]
  [[ "$output" == *"this lane already has 1 device(s) booted: keep one booted device per lane"* ]]
  [[ "$output" != *"no device counts"* ]]
  run boot --max-booted 0 -- true
  [ "$status" -eq 2 ]
}

@test "a boot waits while another name holds the whole host (device-lock.sh --host), not for its own claim (#616)" {
  DL="$SCRIPTS/device-lock.sh"
  # Held by this test's shell, an ancestor of the boot: a sibling lane under one claude process.
  "$DL" claim --name measure --pid $$ --host >/dev/null
  run boot --wait 0 -- bash -c 'echo booted'
  [ "$status" -eq 75 ]
  [[ "$output" == *"still waiting for the whole-host device claim of measure to end (device-lock.sh claim --host) after 0s"* ]]
  [[ "$output" != *booted* ]]
  [ "$(holders)" -eq 0 ]
  # The claim's own name boots under it, by flag or by environment.
  run boot --wait 0 --lock-name measure -- bash -c 'echo booted'
  [ "$status" -eq 0 ]
  [ "$output" = booted ]
  ORCHESTRATE_DEVICE_LOCK_NAME=measure run boot --wait 0 -- bash -c 'echo booted'
  [ "$output" = booted ]
  # A waiting boot goes once the claim is released.
  boot -- bash -c "echo booted >'$T/out'" 2>"$T/err" &
  pid=$!
  await 'grep -c "waiting for the whole-host device claim of measure" "$T/err" >/dev/null'
  [ ! -e "$T/out" ]
  "$DL" release --name measure >/dev/null
  rc=0; wait "$pid" || rc=$?
  [ "$rc" -eq 0 ]
  [ "$(cat "$T/out")" = booted ]
  # A device claim, or a host claim whose holder died, does not hold boots.
  "$DL" claim --name lane-a --pid $$ --device emulator-5554 >/dev/null
  run boot --wait 0 -- bash -c 'echo booted'
  [ "$output" = booted ]
  "$DL" release --name lane-a >/dev/null
  ( "$DL" claim --name gone --pid "$BASHPID" --host >/dev/null )
  run boot --wait 0 -- bash -c 'echo booted'
  [ "$output" = booted ]
  # A device-lock.sh that cannot answer is named, and the gate is the load alone.
  printf '#!/bin/sh\nexit 1\n' >"$T/stubs/device-lock.sh"; chmod +x "$T/stubs/device-lock.sh"
  run boot --wait 0 -- bash -c 'echo booted'
  [ "$status" -eq 0 ]
  [[ "$output" == *"device-lock.sh status --host failed; not gating on a whole-host claim"* ]]
}

@test "a caller's own host claim never holds its boot: by name or by token, never by holder PID (#616)" {
  DL="$SCRIPTS/device-lock.sh"
  # The briefs' flow: a bare claim (a host claim) held by this shell, then a boot that names it.
  # Without the name the boot waits: a shared ancestor (one claude process) is not ownership.
  "$DL" claim --name verify-x --pid $$ >/dev/null
  run boot --wait 0 --lock-name verify-x -- bash -c 'echo booted'
  [ "$status" -eq 0 ]
  [ "$output" = booted ]
  run boot --wait 0 --lock-name lane-b -- bash -c 'echo booted'
  [ "$status" -eq 75 ]
  [[ "$output" == *"the whole-host device claim of verify-x to end"* ]]
  "$DL" release --name verify-x >/dev/null
  # A claim with no holder PID is the caller's own by its token, not by any other token.
  t=$("$DL" claim --name verify-y --no-pid | sed -n 's/^token //p')
  ORCHESTRATE_DEVICE_LOCK_TOKEN=$t run boot --wait 0 -- bash -c 'echo booted'
  [ "$status" -eq 0 ]
  [ "$output" = booted ]
  ORCHESTRATE_DEVICE_LOCK_TOKEN=0123abcd run boot --wait 0 -- bash -c 'echo booted'
  [ "$status" -eq 75 ]
  [[ "$output" == *"the whole-host device claim of verify-y to end"* ]]
  run "$DL" status --host --token "$t"
  [[ "$output" == "held name=verify-y pid=0 age="*" live=yes own=yes" ]]
  run "$DL" status --host
  [[ "$output" != *own=yes* ]]
}

@test "a boot waiting on another's host claim does not hold the slot: the holder's own boot gets it (#616)" {
  DL="$SCRIPTS/device-lock.sh"
  "$DL" claim --name measure --no-pid --host >/dev/null
  # A lane's boot waits on the claim; the measurement's own boot goes while it waits.
  boot --wait 15 -- bash -c "echo lane >'$T/out'" 2>"$T/err" &
  pid=$!
  await 'grep -c "waiting for the whole-host device claim of measure" "$T/err" >/dev/null'
  run boot --wait 5 --lock-name measure -- bash -c 'echo measured'
  [ "$status" -eq 0 ]
  [ "$output" = measured ]
  [ ! -e "$T/out" ]
  "$DL" release --name measure >/dev/null
  rc=0; wait "$pid" || rc=$?
  [ "$rc" -eq 0 ]
  [ "$(cat "$T/out")" = lane ]
  # A claim made while a lane holds the slot (here, waiting for the load): the lane gives the slot
  # up once the load admits, and the measurement's boot, waiting for the slot, gets it.
  rm -f "$T/out" "$T/err"
  echo 235.00 >"$LOADF"
  boot --wait 15 -- bash -c "echo lane >'$T/out'" 2>"$T/err" &
  pid=$!
  await 'grep -c "waiting for the load to fall" "$T/err" >/dev/null'
  "$DL" claim --name measure --no-pid --host >/dev/null
  boot --wait 10 --lock-name measure -- bash -c "echo measured >'$T/m'" 2>"$T/merr" &
  mpid=$!
  await 'grep -c "waiting for another lane.s boot to settle" "$T/merr" >/dev/null'
  put "$LOADF" 5.20
  rc=0; wait "$mpid" || rc=$?
  [ "$rc" -eq 0 ]
  [ "$(cat "$T/m")" = measured ]
  [ ! -e "$T/out" ]
  "$DL" release --name measure >/dev/null
  rc=0; wait "$pid" || rc=$?
  [ "$rc" -eq 0 ]
  [ "$(cat "$T/out")" = lane ]
}

# repo_dir DIR SLUG...: a checkout at DIR with one github.com remote per SLUG.
repo_dir() {
  local d=$1 i=0 s
  shift
  git init -q "$d"
  for s in "$@"; do git -C "$d" remote add "r$i" "https://github.com/$s.git"; i=$((i + 1)); done
}

@test "a host claim made from one repo's checkout, or from none, holds a boot in another repo's (#626)" {
  DL="$SCRIPTS/device-lock.sh"
  unset ORCHESTRATE_DEVICE_LOCK_DIR
  export ORCHESTRATE_STATE_DIR="$T/state"
  repo_dir "$T/a" o/a; repo_dir "$T/b" o/b; mkdir -p "$T/none"
  (cd "$T/a" && "$DL" claim --name measure --no-pid --host >/dev/null)
  cd "$T/b"
  run boot --wait 0 -- bash -c 'echo booted'
  [ "$status" -eq 75 ]
  [[ "$output" == *"the whole-host device claim of measure to end"* ]]
  (cd "$T/a" && "$DL" release --name measure >/dev/null)
  (cd "$T/none" && "$DL" claim --name measure2 --no-pid --host >/dev/null)
  run boot --wait 0 -- bash -c 'echo booted'
  [ "$status" -eq 75 ]
  [[ "$output" == *"the whole-host device claim of measure2 to end"* ]]
  (cd "$T/none" && "$DL" release --name measure2 >/dev/null)
  run boot --wait 0 -- bash -c 'echo booted'
  [ "$output" = booted ]
}

@test "a waiting boot resolves the lock files once: no repo lookup (gh) per poll (#626)" {
  DL="$SCRIPTS/device-lock.sh"
  unset ORCHESTRATE_DEVICE_LOCK_DIR
  export ORCHESTRATE_STATE_DIR="$T/state"
  # Two remotes: the repo comes from gh, a stub that counts its calls.
  repo_dir "$T/b" o/b o/b-fork; mkdir -p "$T/bin" "$T/none"
  cat >"$T/bin/gh" <<STUB
#!/bin/sh
echo "\$*" >>"$T/gh.calls"
echo '{"nameWithOwner":"o/b"}'
STUB
  chmod +x "$T/bin/gh"
  (cd "$T/none" && "$DL" claim --name measure --no-pid --host >/dev/null)
  cd "$T/b"
  PATH="$T/bin:$PATH" run boot --wait 1 -- bash -c 'echo booted'
  [ "$status" -eq 75 ]
  [[ "$output" == *"the whole-host device claim of measure to end"* ]]
  [ "$(wc -l <"$T/gh.calls" | tr -d ' ')" -eq 1 ]
  [ -d "$T/state/o__b" ]
}

@test "usage, and the briefs and docs send device boots through the gate" {
  run "$SCRIPTS/boot-slot.sh"
  [ "$status" -eq 2 ]
  run boot --load-factor x -- true
  [ "$status" -eq 2 ]
  run boot --wait soon -- true
  [ "$status" -eq 2 ]
  [ ! -e "$LOADF.calls" ]
  D="$ROOT/skills/orchestrate"
  for f in "$D/roles/verification.md" "$D/roles/verify-batch.md" "$D/host-load.md" "$D/SKILL.md" "$ROOT/README.md"; do
    grep -qF 'boot-slot.sh' "$f" || { echo "no boot-slot.sh in ${f#"$ROOT"/}"; return 1; }
  done
  grep -qF 'one at a time, shutting each down' "$D/roles/verification.md"
  # A lane that claims, then boots, names its claim to the gate (#616).
  grep -qF 'boot-slot.sh --lock-name verify-<batch> --' "$D/roles/verification.md"
  grep -qF 'boot-slot.sh --lock-name verify-batch-<name> --' "$D/roles/verify-batch.md"
  grep -qF 'pause' "$D/host-load.md"
}
