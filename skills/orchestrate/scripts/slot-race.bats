#!/usr/bin/env bats
# Slot claims against the stale sweep (#236): a claim in progress is never swept, a live holder is
# never swept, and a claim that lost its slot retries. The windows are opened deterministically with
# the test-only pause points in _slots.sh (SLOT_TEST_PAUSE=POINT:DIR), not with sleeps. The pool lock
# (#524) is a flock on POOL/.lock.flock (fd 8) and the POOL/.lock directory under it: only the flock
# holder breaks a dead holder's lock, after re-reading it, so two waiters never both hold the pool
# lock, a live holder's lock is never broken, and no slot command holds the flock.
# Run: bats slot-race.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  export ORCHESTRATE_SLOT_DIR="$BATS_TEST_TMPDIR/slots" SLOT_POLL=0.05 ORCHESTRATE_BUILD_ROOT="$BATS_TEST_TMPDIR/build"
  unset ORCHESTRATE_GATE_ENV SLOT_TEST_PAUSE
  T=$BATS_TEST_TMPDIR L="$BATS_TEST_TMPDIR/log"
  mkdir -p "$T/a" "$T/b"
}

gate() { "$SCRIPTS/gate-slot.sh" "$@"; }
held() { echo "while [ ! -e '$T/release-$1' ]; do sleep 0.05; done"; }
release() { touch "$T/release-$1"; }
await() { local _; for _ in $(seq 1 200); do eval "$1" && return 0; sleep 0.05; done; echo "timed out: $1"; return 1; }
stale_slot() {
  mkdir -p "$ORCHESTRATE_SLOT_DIR/gate/slot-1"
  printf '999999\nMon Jan 1 00:00:00 1990\nghost\n' >"$ORCHESTRATE_SLOT_DIR/gate/slot-1/holder"
}

teardown() {
  release a; release b
  touch "$T/a/claim.go" "$T/a/sweep.go" "$T/b/claim.go" "$T/b/sweep.go" "$T/unflock"
  touch "$T/a/lockmv.go" "$T/a/lockbreak.go" "$T/b/lockmv.go" "$T/b/lockbreak.go"
  if [[ -n "${flock_pid:-}" ]]; then kill "$flock_pid" 2>/dev/null || true; fi
  if [[ -n "${live_pid:-}" ]]; then kill "$live_pid" 2>/dev/null || true; fi
}

# shims: $T/bin with two test hooks. mv of a pool lock dir (how the lock was broken before #524)
# marks DIR/lockmv.reached and waits for DIR/lockmv.go, DIR from SLOT_TEST_PAUSE; LOCK_LIE (a file)
# answers the first read of a .lock/pid, by cat or sed, with its content: a pid read before the
# lock changed hands.
shims() {
  mkdir -p "$T/bin"
  printf '%s\n' '#!/usr/bin/env bash' \
    'if [[ "${1:-}" == */.lock && "${SLOT_TEST_PAUSE:-}" == *:* ]]; then' \
    '  d=${SLOT_TEST_PAUSE#*:}; touch "$d/lockmv.reached"' \
    '  for _ in $(seq 1 200); do [[ -e "$d/lockmv.go" ]] && break; sleep 0.05; done' \
    'fi' \
    "exec $(command -v mv) \"\$@\"" >"$T/bin/mv"
  printf '%s\n' '#!/usr/bin/env bash' \
    'if [[ -n "${LOCK_LIE:-}" && "${1:-}" == */.lock/pid ]] && mkdir "$LOCK_LIE.used" 2>/dev/null; then exec cat "$LOCK_LIE"; fi' \
    "exec $(command -v cat) \"\$@\"" >"$T/bin/cat"
  printf '%s\n' '#!/usr/bin/env bash' \
    'if [[ -n "${LOCK_LIE:-}" && "${1:-} ${2:-}" == "-n 1p" && "${3:-}" == */.lock/pid ]] && mkdir "$LOCK_LIE.used" 2>/dev/null; then exec cat "$LOCK_LIE"; fi' \
    "exec $(command -v sed) \"\$@\"" >"$T/bin/sed"
  chmod +x "$T/bin/mv" "$T/bin/cat" "$T/bin/sed"
}
lstart() { ps -o lstart= -p "$1" | sed 's/^ *//; s/ *$//; s/  */ /g'; }
dead_pid() { sleep 0 & local p=$!; wait "$p"; echo "$p"; }
# flock_free FILE: nobody holds the flock on FILE (a new open of it can take it at once).
flock_free() { perl -MFcntl=:flock -e 'open(my $f, ">>", $ARGV[0]) or exit 2; flock($f, LOCK_EX|LOCK_NB) or exit 1' "$1"; }
# hold_flock FILE: a live process (flock_pid) holds the flock on FILE until $T/unflock exists.
hold_flock() {
  perl -MFcntl=:flock -e 'open(my $f, ">>", $ARGV[0]) or die; flock($f, LOCK_EX) or die;
    open(my $m, ">", $ARGV[1]) or die; close $m;
    for (1 .. 600) { last if -e $ARGV[2]; select(undef, undef, undef, 0.05) }' "$1" "$T/flocked" "$T/unflock" 3>&- &
  flock_pid=$!
  await '[ -e "$T/flocked" ]'
}
# first_breaker: the waiter (a or b) let through first: the one at lockbreak (it holds the flock),
# else a (before #524 both wait at lockmv).
first_breaker() { if [ -e "$T/b/lockbreak.reached" ]; then echo b; else echo a; fi; }
both_judged() {
  { [ -e "$T/a/lockmv.reached" ] && [ -e "$T/b/lockmv.reached" ]; } ||
    { ls "$T"/[ab]/lockbreak.reached && ls "$T"/[ab]/lockwait.reached; } >/dev/null 2>&1
}
let_through() { touch "$T/$1/lockmv.go" "$T/$1/lockbreak.go"; }

@test "a sweeper that judged a slot stale never takes a claim made since; one gate runs at a time" {
  stale_slot
  # B judges slot-1 stale and pauses just before sweeping it.
  SLOT_TEST_PAUSE="sweep:$T/b" gate --slots 1 --wait 20 -- bash -c "echo start >>'$L'; $(held a); echo end >>'$L'" 2>"$T/b.err" &
  await '[ -e "$T/b/sweep.reached" ]'
  # A arrives meanwhile: it either waits for B's sweep or claims slot-1 and pauses mid-write.
  SLOT_TEST_PAUSE="claim,lockwait:$T/a" gate --slots 1 --wait 20 -- bash -c "echo start >>'$L'; $(held a); echo end >>'$L'" 2>"$T/a.err" &
  await '[ -e "$T/a/claim.reached" ] || [ -e "$T/a/lockwait.reached" ]'
  touch "$T/b/sweep.go"
  touch "$T/a/claim.go"
  await '[ "$(grep -c start "$L" 2>/dev/null)" = 1 ]'
  sleep 0.3   # time for the other gate to start, if it did not wait
  [ "$(grep -c start "$L")" -eq 1 ]
  [ "$(find "$ORCHESTRATE_SLOT_DIR/gate" -name holder | wc -l | tr -d ' ')" -eq 1 ]
  release a
  wait
  [ "$(tr '\n' ' ' <"$L")" = "start end start end " ]
  run cat "$T/a.err" "$T/b.err"
  [[ "$output" != *"No such file"* ]]
  [[ "$output" != *"cannot stat"* ]]
  [ ! -e "$ORCHESTRATE_SLOT_DIR/gate/slot-1" ]
}

@test "a claim whose slot vanished mid-write retries and holds a complete slot" {
  SLOT_TEST_PAUSE="claim:$T/a" gate --slots 1 --wait 20 -- bash -c "cat '$ORCHESTRATE_SLOT_DIR/gate/slot-1/holder' >'$T/seen'" 2>"$T/a.err" &
  await '[ -e "$T/a/claim.reached" ]'
  # The slot is swept out from under the claimer (as a lock-breaking sweeper would).
  rm -rf "$ORCHESTRATE_SLOT_DIR/gate/slot-1"
  touch "$T/a/claim.go"
  wait
  [ "$(sed -n 3p "$T/seen")" = gate ]
  run cat "$T/a.err"
  [[ "$output" != *"No such file"* ]]
  [[ "$output" != *"cannot stat"* ]]
}

@test "a live holder is not swept when its start time cannot be read" {
  mkdir -p "$ORCHESTRATE_SLOT_DIR/gate/slot-1" "$T/bin"
  printf '%s\nMon Jan 1 00:00:00 1990\nlive\n' "$$" >"$ORCHESTRATE_SLOT_DIR/gate/slot-1/holder"
  # ps fails under load: no start time to compare.
  printf '#!/bin/sh\nexit 1\n' >"$T/bin/ps"; chmod +x "$T/bin/ps"
  PATH="$T/bin:$PATH" run gate --slots 1 --wait 1 -- true
  [ "$status" -eq 75 ]
  [ "$(sed -n 3p "$ORCHESTRATE_SLOT_DIR/gate/slot-1/holder")" = live ]
}

@test "a holder written while ps failed (no start time) still counts as live" {
  mkdir -p "$ORCHESTRATE_SLOT_DIR/gate/slot-1"
  printf '%s\n\nlive\n' "$$" >"$ORCHESTRATE_SLOT_DIR/gate/slot-1/holder"
  run gate --slots 1 --wait 1 -- true
  [ "$status" -eq 75 ]
  [ "$(sed -n 3p "$ORCHESTRATE_SLOT_DIR/gate/slot-1/holder")" = live ]
}

@test "a lock left by a dead claimer is broken, so gates do not stall" {
  mkdir -p "$ORCHESTRATE_SLOT_DIR/gate/.lock"
  echo 999999 >"$ORCHESTRATE_SLOT_DIR/gate/.lock/pid"
  run gate --slots 1 --wait 5 -- echo ran
  [ "$status" -eq 0 ]
  [ "$output" = ran ]
}

@test "a live claimer's lock makes slot_try give up within its bound; an hour-old one is broken" {
  source "$SCRIPTS/_slots.sh"
  mkdir -p "$ORCHESTRATE_SLOT_DIR/gate/.lock"
  echo "$$" >"$ORCHESTRATE_SLOT_DIR/gate/.lock/pid"
  run slot_try gate 1 "$$" unit
  [ "$status" -eq 1 ]
  [ ! -e "$ORCHESTRATE_SLOT_DIR/gate/slot-1" ]
  touch -t "$(date -d '-1 hour' +%Y%m%d%H%M 2>/dev/null || date -v-1H +%Y%m%d%H%M)" "$ORCHESTRATE_SLOT_DIR/gate/.lock"
  run slot_try gate 1 "$$" unit
  [ "$status" -eq 0 ]
  [ "$output" = "$ORCHESTRATE_SLOT_DIR/gate/slot-1" ]
  [ "$(sed -n 3p "$ORCHESTRATE_SLOT_DIR/gate/slot-1/holder")" = unit ]
  [ ! -e "$ORCHESTRATE_SLOT_DIR/gate/.lock" ]
}

@test "a live holder's pool lock (pid and start time) is never broken, however old (#524)" {
  source "$SCRIPTS/_slots.sh"
  mkdir -p "$ORCHESTRATE_SLOT_DIR/gate/.lock"
  lstart "$$" >"$ORCHESTRATE_SLOT_DIR/gate/.lock/start"
  echo "$$" >"$ORCHESTRATE_SLOT_DIR/gate/.lock/pid"
  touch -t "$(date -d '-1 hour' +%Y%m%d%H%M 2>/dev/null || date -v-1H +%Y%m%d%H%M)" "$ORCHESTRATE_SLOT_DIR/gate/.lock"
  run slot_try gate 1 "$$" unit
  [ "$status" -eq 1 ]
  [ "$(cat "$ORCHESTRATE_SLOT_DIR/gate/.lock/pid")" = "$$" ]
  [ ! -e "$ORCHESTRATE_SLOT_DIR/gate/slot-1" ]
  # The same pid with another start time (a reused pid): broken at once.
  echo "Mon Jan 1 00:00:00 1990" >"$ORCHESTRATE_SLOT_DIR/gate/.lock/start"
  run slot_try gate 1 "$$" unit
  [ "$status" -eq 0 ]
  [ "$output" = "$ORCHESTRATE_SLOT_DIR/gate/slot-1" ]
  [ ! -e "$ORCHESTRATE_SLOT_DIR/gate/.lock" ]
}

@test "two waiters on a dead holder's pool lock: exactly one holds it (#524)" {
  shims
  mkdir -p "$ORCHESTRATE_SLOT_DIR/gate/.lock"
  dead_pid >"$ORCHESTRATE_SLOT_DIR/gate/.lock/pid"
  # Each waiter retries slot_try of a two-slot pool as the wrappers do, writes the slot it got and
  # stays alive (so its slot stays live) until $T/release-X.
  for w in a b; do
    SLOT_TEST_PAUSE="claim,lockbreak,lockwait:$T/$w" PATH="$T/bin:$PATH" bash -c '
      source "$1/_slots.sh"
      until s=$(slot_try gate 2 $$ "$2"); do sleep 0.05; done
      echo "$s" >"$3.slot"
      while [ ! -e "$3/../release-$2" ]; do sleep 0.05; done' _ "$SCRIPTS" "$w" "$T/$w" &
  done
  # Both have judged the lock dead (before #524), or one holds the flock and judged it while the
  # other waits for the flock.
  await both_judged
  first=$(first_breaker) second=b
  [ "$first" = a ] || second=a
  let_through "$first"
  await '[ -e "$T/$first/claim.reached" ]'
  # The first holds the pool lock, paused mid-claim; the second's verdict must not let it in.
  let_through "$second"
  sleep 0.5
  [ ! -e "$T/$second/claim.reached" ]
  touch "$T/a/claim.go" "$T/b/claim.go"
  await '[ -s "$T/a.slot" ] && [ -s "$T/b.slot" ]'
  [ "$(cat "$T/a.slot")" != "$(cat "$T/b.slot")" ]
  [ "$(find "$ORCHESTRATE_SLOT_DIR/gate" -name holder | wc -l | tr -d ' ')" -eq 2 ]
  release a; release b
  wait
  [ ! -e "$ORCHESTRATE_SLOT_DIR/gate/.lock" ]
}

@test "a live third holder's pool lock is never removed on a pid read before it changed hands (#524)" {
  shims
  source "$SCRIPTS/_slots.sh"
  pool="$ORCHESTRATE_SLOT_DIR/gate"
  dead_pid >"$T/p1"
  mkdir -p "$pool/.lock"
  # P3 holds the flock and the lock dir; the waiter's first read of the pid answers P1, a holder
  # that has since released and exited.
  hold_flock "$pool/.lock.flock"
  lstart "$flock_pid" >"$pool/.lock/start"
  echo "$flock_pid" >"$pool/.lock/pid"
  LOCK_LIE="$T/p1" PATH="$T/bin:$PATH" run slot_try gate 1 "$$" unit
  [ "$status" -eq 1 ]
  [ "$(cat "$pool/.lock/pid")" = "$flock_pid" ]
  [ ! -e "$pool/slot-1" ]
  touch "$T/unflock"
  wait "$flock_pid"
  # The flock free, the lock dir a live process's (an older copy's, which takes no flock): the
  # flock holder's stale verdict on P1 is re-read before the removal, and the lock stays.
  rm -rf "$T/p1.used"
  sleep 300 &
  live_pid=$!
  lstart "$live_pid" >"$pool/.lock/start"
  echo "$live_pid" >"$pool/.lock/pid"
  LOCK_LIE="$T/p1" PATH="$T/bin:$PATH" run slot_try gate 1 "$$" unit
  [ "$status" -eq 1 ]
  [ -e "$T/p1.used" ]
  [ "$(cat "$pool/.lock/pid")" = "$live_pid" ]
  [ ! -e "$pool/slot-1" ]
}

@test "a one-slot pool left by a killed wrapper, two new wrappers: never two in the slot (#524)" {
  shims
  # The killed wrapper left the pool lock (its dead pid) and its slot.
  mkdir -p "$ORCHESTRATE_SLOT_DIR/gate/.lock"
  dead_pid >"$ORCHESTRATE_SLOT_DIR/gate/.lock/pid"
  stale_slot
  for w in a b; do
    SLOT_TEST_PAUSE="sweep,lockbreak,lockwait:$T/$w" PATH="$T/bin:$PATH" \
      gate --slots 1 --wait 20 -- bash -c "echo start >>'$L'; $(held a); echo end >>'$L'" 2>"$T/$w.err" &
  done
  await both_judged
  first=$(first_breaker) second=b
  [ "$first" = a ] || second=a
  let_through "$first"
  # The first holds the pool lock and judged the dead wrapper's slot stale, before its move.
  await '[ -e "$T/$first/sweep.reached" ]'
  touch "$T/$second/sweep.go"
  let_through "$second"
  sleep 0.5   # time for the second to take the slot, if it can
  touch "$T/$first/sweep.go"
  await '[ "$(grep -c start "$L" 2>/dev/null)" -ge 1 ]'
  sleep 0.3   # time for the other gate to start, if it did not wait
  [ "$(grep -c start "$L")" -eq 1 ]
  release a
  wait
  [ "$(tr '\n' ' ' <"$L")" = "start end start end " ]
  [ ! -e "$ORCHESTRATE_SLOT_DIR/gate/slot-1" ]
}

@test "the pool flock is released before slot_try returns; a slot's command never holds it (#524)" {
  source "$SCRIPTS/_slots.sh"
  pool="$ORCHESTRATE_SLOT_DIR/gate"
  # Called in this shell, not in $(...): fd 8 is closed again when it returns.
  slot_try gate 1 "$$" unit >"$T/out"
  [ "$(cat "$T/out")" = "$pool/slot-1" ]
  [ -f "$pool/.lock.flock" ]
  [ ! -e "$pool/.lock" ]
  [ ! -e /dev/fd/8 ]
  flock_free "$pool/.lock.flock"
  slot_release "$pool/slot-1" "$$"
  # A wrapper's command: no fd 8, and the flock is free while it runs in the slot.
  run gate --slots 1 --wait 5 -- bash -c "if [ -e /dev/fd/8 ]; then echo fd8; fi
    perl -MFcntl=:flock -e 'open(my \$f, \">>\", \$ARGV[0]) or exit 2; flock(\$f, LOCK_EX|LOCK_NB) or exit 1' '$pool/.lock.flock' && echo free"
  [ "$status" -eq 0 ]
  [ "$output" = free ]
}

@test "the pool lock's pid is the process that holds the flock, under bash 5 and 3.2 (#524)" {
  for b in bash "${BASH32:-/bin/bash}"; do
    rm -rf "$T/c"; mkdir -p "$T/c"
    SLOT_TEST_PAUSE="claim:$T/c" "$b" -c 'source "$1/_slots.sh"; s=$(slot_try gate 1 $$ unit); echo $$ >"$2/wrapper"' _ "$SCRIPTS" "$T/c" &
    await '[ -e "$T/c/claim.reached" ]'
    p=$(cat "$ORCHESTRATE_SLOT_DIR/gate/.lock/pid")
    # The $(...) subshell: its parent is the wrapper's shell, and its start time is recorded.
    [ "$(cat "$ORCHESTRATE_SLOT_DIR/gate/.lock/start")" = "$(lstart "$p")" ]
    w=$(ps -o ppid= -p "$p" | tr -d ' ')
    touch "$T/c/claim.go"
    wait
    [ "$(cat "$T/c/wrapper")" = "$w" ]
    rm -rf "$ORCHESTRATE_SLOT_DIR/gate"
  done
}

@test "a pool lock with a non-numeric pid is busy while fresh and broken once a minute old (#524)" {
  source "$SCRIPTS/_slots.sh"
  mkdir -p "$ORCHESTRATE_SLOT_DIR/gate/.lock"
  echo garbage >"$ORCHESTRATE_SLOT_DIR/gate/.lock/pid"
  run slot_try gate 1 "$$" unit
  [ "$status" -eq 1 ]
  [ "$(cat "$ORCHESTRATE_SLOT_DIR/gate/.lock/pid")" = garbage ]
  touch -t "$(date -d '-1 hour' +%Y%m%d%H%M 2>/dev/null || date -v-1H +%Y%m%d%H%M)" "$ORCHESTRATE_SLOT_DIR/gate/.lock"
  run slot_try gate 1 "$$" unit
  [ "$status" -eq 0 ]
  [ "$output" = "$ORCHESTRATE_SLOT_DIR/gate/slot-1" ]
  [ ! -e "$ORCHESTRATE_SLOT_DIR/gate/.lock" ]
}

@test "slot_lock that cannot write its owner removes the half-made lock and fails (#524)" {
  mkdir -p "$ORCHESTRATE_SLOT_DIR/gate"
  run bash -c 'source "$1/_slots.sh"; printf() { return 1; }; slot_lock "$2"' _ "$SCRIPTS" "$ORCHESTRATE_SLOT_DIR/gate"
  [ "$status" -eq 1 ]
  [ ! -e "$ORCHESTRATE_SLOT_DIR/gate/.lock" ]
}

@test "slot_unlock leaves a pool lock another process holds (#524)" {
  source "$SCRIPTS/_slots.sh"
  mkdir -p "$ORCHESTRATE_SLOT_DIR/gate/.lock"
  echo 999999 >"$ORCHESTRATE_SLOT_DIR/gate/.lock/pid"
  run bash -c 'source "$1/_slots.sh"; slot_me=$$ slot_mystart=x; exec 8>>"$2/.lock.flock"; slot_unlock "$2"' \
    _ "$SCRIPTS" "$ORCHESTRATE_SLOT_DIR/gate"
  [ "$status" -eq 0 ]
  [ "$(cat "$ORCHESTRATE_SLOT_DIR/gate/.lock/pid")" = 999999 ]
}

# tombs: how many pool lock tombstones (.lock.dead.*) the gate pool holds.
tombs() { find "$ORCHESTRATE_SLOT_DIR/gate" -maxdepth 1 -name '.lock.dead.*' | wc -l | tr -d ' '; }
# paused_try DIR: slot_try of the gate pool in a background shell (pid in $a) that pauses at bury,
# marking DIR/bury.reached, and waits there for DIR/bury.go.
paused_try() {
  SLOT_TEST_PAUSE="bury:$1" bash -c 'source "$1/_slots.sh"; slot_try gate 1 $$ unit' _ "$SCRIPTS" >/dev/null 2>&1 3>&- &
  a=$!
  await "[ -e '$1/bury.reached' ]"
}

@test "a process killed between the rename and the removal of the pool lock blocks nobody (#531)" {
  source "$SCRIPTS/_slots.sh"
  pool="$ORCHESTRATE_SLOT_DIR/gate"
  # Paused mid-release, alive: it holds the flock, so a waiter neither takes the lock nor sweeps
  # its tombstone.
  paused_try "$T/a"
  run slot_try gate 1 "$$" unit
  [ "$status" -eq 1 ]
  [ "$(tombs)" -eq 1 ]
  # Killed there: the pool lock is gone already; the next slot_try takes it at once (not after a
  # minute), sweeps the tombstone, and the killed process's slot.
  kill -9 "$a"
  wait "$a" || true
  [ ! -e "$pool/.lock" ]
  run slot_try gate 1 "$$" unit
  [ "$status" -eq 0 ]
  [ "$output" = "$pool/slot-1" ]
  [ "$(tombs)" -eq 0 ]
  [ ! -e "$pool/.lock" ]
  slot_release "$pool/slot-1" "$$"
  # Killed mid-break of a dead holder's pool lock: the same.
  mkdir "$pool/.lock"
  dead_pid >"$pool/.lock/pid"
  paused_try "$T/b"
  kill -9 "$a"
  wait "$a" || true
  [ ! -e "$pool/.lock" ]
  [ "$(tombs)" -eq 1 ]
  run slot_try gate 1 "$$" unit
  [ "$status" -eq 0 ]
  [ "$(tombs)" -eq 0 ]
}

@test "a dead holder's pool lock with something else in it is left alone (#531)" {
  source "$SCRIPTS/_slots.sh"
  pool="$ORCHESTRATE_SLOT_DIR/gate"
  mkdir -p "$pool/.lock"
  dead_pid >"$pool/.lock/pid"
  touch "$pool/.lock/other"
  run slot_try gate 1 "$$" unit
  [ "$status" -eq 1 ]
  [ -f "$pool/.lock/other" ]
  [ ! -e "$pool/slot-1" ]
}
