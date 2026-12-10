#!/usr/bin/env bats
# orch_timeout (_lib.sh, #476): the watchdog, its sleep included, is gone when the call returns.
# Run: bats orch-timeout.bats

setup() {
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  # A sleep shim that records its own PID (the exec keeps it), so the test checks only the
  # sleeps this test started, never a global process search.
  mkdir -p "$BATS_TEST_TMPDIR/shim"
  REAL_SLEEP=$(command -v sleep)
  cat >"$BATS_TEST_TMPDIR/shim/sleep" <<SH
#!/bin/sh
echo \$\$ >>"$BATS_TEST_TMPDIR/sleep.pids"
exec "$REAL_SLEEP" "\$@"
SH
  chmod +x "$BATS_TEST_TMPDIR/shim/sleep"
  export PATH="$BATS_TEST_TMPDIR/shim:$PATH"
}

# alive PID...: succeeds when any of the PIDs still exists.
alive() { local p; for p in "$@"; do ! kill -0 "$p" 2>/dev/null || return 0; done; return 1; }

@test "a fast command leaves no watchdog sleep behind" {
  run bash -c 'source "$1/_lib.sh"; orch_timeout 30 "$2" 0.5' _ "$SCRIPTS" "$REAL_SLEEP"
  [ "$status" -eq 0 ]
  [ -s "$BATS_TEST_TMPDIR/sleep.pids" ]
  ! alive $(cat "$BATS_TEST_TMPDIR/sleep.pids")
}

@test "a fast command with output and a failing status leaves no sleep, and keeps both" {
  run bash -c 'source "$1/_lib.sh"; orch_timeout 30 bash -c "echo out; echo err >&2; exit 7"' _ "$SCRIPTS"
  [ "$status" -eq 7 ]
  [[ "$output" == *out* && "$output" == *err* ]]
  ! alive $(cat "$BATS_TEST_TMPDIR/sleep.pids")
}

@test "exit codes pass through, including 0 and 1" {
  run bash -c 'source "$1/_lib.sh"; orch_timeout 30 bash -c "exit 0"' _ "$SCRIPTS"
  [ "$status" -eq 0 ]
  run bash -c 'source "$1/_lib.sh"; orch_timeout 30 bash -c "exit 1"' _ "$SCRIPTS"
  [ "$status" -eq 1 ]
  ! alive $(cat "$BATS_TEST_TMPDIR/sleep.pids")
}

@test "stdout is preserved" {
  run bash -c 'source "$1/_lib.sh"; out=$(orch_timeout 30 printf "%s\n" a b); echo "[$out]"' _ "$SCRIPTS"
  [ "$output" = "[a
b]" ]
  ! alive $(cat "$BATS_TEST_TMPDIR/sleep.pids")
}

@test "a slow command is killed at the deadline with exit 124, and no sleep survives" {
  start=$SECONDS
  run bash -c 'source "$1/_lib.sh"; orch_timeout 1 bash -c "sleep 20 & wait"' _ "$SCRIPTS"
  [ "$status" -eq 124 ]
  [ $((SECONDS - start)) -lt 8 ]
  # Every sleep this test started (the watchdog's and the command's) is gone.
  ! alive $(cat "$BATS_TEST_TMPDIR/sleep.pids")
}

@test "a command that exits non-zero when its child is killed first is still reported as 124 (#585)" {
  # Like git when ssh dies before git's own SIGTERM lands: it ignores TERM and exits 128 on the
  # child's death, so only the watchdog knows the deadline passed.
  run bash -c 'source "$1/_lib.sh"; orch_timeout 1 bash -c "trap \"\" TERM; sleep 20 & wait; exit 128"' _ "$SCRIPTS"
  [ "$status" -eq 124 ]
  ! alive $(cat "$BATS_TEST_TMPDIR/sleep.pids")
}
