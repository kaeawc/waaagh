#!/usr/bin/env bats
# orch_pause (_lib.sh) and pause_helper.bash (#482): named pause points that let a test choose the
# order in which racing processes pass real script steps, so a model's counterexample replays as a
# deterministic test instead of a sleep injected between two lines. docs/controlled-interleavings.md
# compares this with PATH shims and with deterministic-simulation tools.
# Run: bats orch-pause.bats

setup() {
  load test_helper
  load pause_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  unset ORCHESTRATE_PAUSE ORCHESTRATE_PAUSE_TIMEOUT
  T=$BATS_TEST_TMPDIR
  # racer: a read-modify-write of a counter with a pause point between the read and the write, the
  # shape of a check-then-act race. Each run appends "<name> read <n>" and "<name> wrote <n+1>".
  cat >"$T/racer.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$1/_lib.sh"
n=$(cat "$2/count")
echo "$3 read $n" >>"$2/log"
orch_pause counter.read
echo $((n + 1)) >"$2/count"
echo "$3 wrote $((n + 1))" >>"$2/log"
EOF
  chmod +x "$T/racer.sh"
}

teardown() {
  local d
  for d in "$T"/pause/*; do [[ ! -d "$d" ]] || pause_release_all "$d"; done
}

@test "unset, or naming other points: a no-op that creates nothing, under set -u" {
  run bash -c 'set -euo pipefail; source "$1/_lib.sh"; orch_pause a.b; echo ok' _ "$SCRIPTS"
  [ "$status" -eq 0 ]
  [ "$output" = ok ]
  d=$(pause_dir x)
  ORCHESTRATE_PAUSE="other,a.bc:$d" run bash -c 'set -euo pipefail; source "$1/_lib.sh"; orch_pause a.b; echo ok' _ "$SCRIPTS"
  [ "$status" -eq 0 ]
  [ "$output" = ok ]
  [ -z "$(ls -A "$d")" ]
  # No DIR part: not a pause spec.
  ORCHESTRATE_PAUSE="a.b" run bash -c 'set -euo pipefail; source "$1/_lib.sh"; orch_pause a.b; echo ok' _ "$SCRIPTS"
  [ "$output" = ok ]
}

@test "a lost update replays every time: A reads, B reads, A writes, B writes" {
  for round in 1 2 3 4 5; do
    rm -rf "$T/pause" "$T/w"; mkdir -p "$T/w"; echo 0 >"$T/w/count"
    a=$(pause_dir a) b=$(pause_dir b)
    ORCHESTRATE_PAUSE="counter.read:$a" "$T/racer.sh" "$SCRIPTS" "$T/w" A & pa=$!
    pause_await "$a" counter.read
    ORCHESTRATE_PAUSE="counter.read:$b" "$T/racer.sh" "$SCRIPTS" "$T/w" B & pb=$!
    pause_await "$b" counter.read
    pause_release "$a" counter.read; wait "$pa"
    pause_release "$b" counter.read; wait "$pb"
    pause_assert_no_timeout "$a"; pause_assert_no_timeout "$b"
    [ "$(cat "$T/w/count")" = 1 ] || { echo "round $round: count $(cat "$T/w/count")"; cat "$T/w/log"; false; }
    [ "$(cat "$T/w/log")" = "$(printf 'A read 0\nB read 0\nA wrote 1\nB wrote 1')" ]
  done
}

@test "the same two processes, the other schedule: B passes first, then A reads after B wrote" {
  for round in 1 2 3 4 5; do
    rm -rf "$T/pause" "$T/w"; mkdir -p "$T/w"; echo 0 >"$T/w/count"
    a=$(pause_dir a) b=$(pause_dir b)
    ORCHESTRATE_PAUSE="counter.read:$b" "$T/racer.sh" "$SCRIPTS" "$T/w" B & pb=$!
    pause_await "$b" counter.read
    pause_release "$b" counter.read; wait "$pb"
    ORCHESTRATE_PAUSE="counter.read:$a" "$T/racer.sh" "$SCRIPTS" "$T/w" A & pa=$!
    pause_release "$a" counter.read; wait "$pa"
    [ "$(cat "$T/w/count")" = 2 ] || { echo "round $round"; cat "$T/w/log"; false; }
    [ "$(cat "$T/w/log")" = "$(printf 'B read 0\nB wrote 1\nA read 1\nA wrote 2')" ]
  done
}

@test "a release sent right after the point is reached is never lost" {
  # The FIFO is opened read-write before .reached is written, so a release right after
  # pause_await always finds a reader holding the pipe. 20 back-to-back runs, none times out.
  for i in $(seq 1 20); do
    d=$(pause_dir "r$i")
    ORCHESTRATE_PAUSE="p:$d" ORCHESTRATE_PAUSE_TIMEOUT=5 bash -c 'source "$1/_lib.sh"; orch_pause p' _ "$SCRIPTS" & p=$!
    pause_release "$d" p
    wait "$p"
    pause_assert_no_timeout "$d"
  done
}

@test "a point reached in a loop is released once per pass" {
  d=$(pause_dir a)
  ORCHESTRATE_PAUSE="loop.top:$d" bash -c 'source "$1/_lib.sh"; for i in 1 2 3; do orch_pause loop.top; echo "$i" >>"$2"; done' _ "$SCRIPTS" "$T/out" & p=$!
  pause_release "$d" loop.top 1
  pause_await "$d" loop.top 2
  [ "$(cat "$T/out")" = 1 ]
  pause_release "$d" loop.top 2
  pause_release "$d" loop.top 3
  wait "$p"
  [ "$(cat "$T/out")" = "$(printf '1\n2\n3')" ]
  [ "$(wc -l <"$d/loop.top.reached" | tr -d ' ')" = 3 ]
}

@test "an unreleased point times out, records it and goes on with exit 0, under set -e" {
  d=$(pause_dir a)
  ORCHESTRATE_PAUSE="p:$d" ORCHESTRATE_PAUSE_TIMEOUT=1 run bash -c 'set -euo pipefail; source "$1/_lib.sh"; orch_pause p; echo after' _ "$SCRIPTS"
  [ "$status" -eq 0 ]
  [ "$output" = after ]
  [ -s "$d/p.timeout" ]
  run pause_assert_no_timeout "$d"
  [ "$status" -eq 1 ]
}

@test "a process killed at a point (the model's death at any step) never runs the next statement" {
  d=$(pause_dir a)
  ORCHESTRATE_PAUSE="before.write:$d" bash -c 'source "$1/_lib.sh"; echo a >"$2"; orch_pause before.write; echo b >"$2"' _ "$SCRIPTS" "$T/out" & p=$!
  pause_await "$d" before.write
  kill -9 "$p"
  wait "$p" || true
  [ "$(cat "$T/out")" = a ]
}

@test "a paused process has no child: no lock fd is inherited while it waits" {
  d=$(pause_dir a)
  # The racer holds a flock on fd 9 while paused, as main-sync.sh and hold.sh do.
  ORCHESTRATE_PAUSE="held:$d" bash -c 'source "$1/_lib.sh"; exec 9>>"$2"; perl -MFcntl=:flock -e "open(my \$f, \">&=\", 9) or exit 2; flock(\$f, LOCK_EX) or exit 1"; orch_pause held' _ "$SCRIPTS" "$T/lock" & p=$!
  pause_await "$d" held
  [ -z "$(pgrep -P "$p" || true)" ]
  # The flock is held (by the paused process alone) until it is released.
  run perl -MFcntl=:flock -e 'open(my $f, ">>", $ARGV[0]) or exit 2; flock($f, LOCK_EX|LOCK_NB) or exit 1' "$T/lock"
  [ "$status" -eq 1 ]
  pause_release "$d" held
  wait "$p"
  run perl -MFcntl=:flock -e 'open(my $f, ">>", $ARGV[0]) or exit 2; flock($f, LOCK_EX|LOCK_NB) or exit 1' "$T/lock"
  [ "$status" -eq 0 ]
}

@test "works under bash 5 and the system bash (3.2 on macOS)" {
  for b in bash "${BASH32:-/bin/bash}"; do
    rm -rf "$T/pause" "$T/out"
    d=$(pause_dir a)
    ORCHESTRATE_PAUSE="x,p:$d" "$b" -c 'set -eu; source "$1/_lib.sh"; orch_pause p; echo done >"$2"' _ "$SCRIPTS" "$T/out" & p=$!
    pause_await "$d" p
    [ ! -e "$T/out" ]
    pause_release "$d" p
    wait "$p"
    [ "$(cat "$T/out")" = done ]
    [ "$(cat "$d/p.reached")" = "$p" ]
    pause_assert_no_timeout "$d"
  done
}
