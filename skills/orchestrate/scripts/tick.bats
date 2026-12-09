#!/usr/bin/env bats
# tick.sh (#456): the one-line tick prompt, a short tick.md, and the owner's settings replaced in
# place, never stacked. State in a per-test ORCHESTRATE_STATE_DIR; no GitHub call is made.
# Run: bats scripts/tick.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  export ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state" ORCHESTRATE_NOW=1790510400
  ST="$ORCHESTRATE_STATE_DIR/o__r"
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  printf '#!/bin/sh\necho "gh $*" >>"%s/gh-calls"\nexit 99\n' "$BATS_TEST_TMPDIR" >"$BATS_TEST_TMPDIR/bin/gh"
  chmod +x "$BATS_TEST_TMPDIR/bin/gh"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
}

tick() { "$SCRIPTS/tick.sh" "$@" --repo o/r; }

@test "set lanes 4 then 6 leaves one lanes line quoting the newer instruction" {
  run tick set lanes 4 --quote "run 4 lanes"
  [ "$status" -eq 0 ]
  ORCHESTRATE_NOW=1790596800 run tick set Lanes 6 --quote "make it six"
  [ "$status" -eq 0 ]
  [ "$(grep -c '^lanes:' "$ST/owner-settings.md")" -eq 1 ]
  [ "$(wc -l <"$ST/owner-settings.md")" -eq 1 ]
  run cat "$ST/owner-settings.md"
  [ "$output" = 'lanes: 6 — 2026-09-28 "make it six"' ]
  run tick get LANES
  [ "$status" -eq 0 ]
  [ "$output" = 6 ]
}

@test "set keeps other keys, collapses old duplicates, and a value with a dash round-trips" {
  mkdir -p "$ST"
  printf 'engines: local — 2026-01-01 "a"\nlanes: 4 — 2026-01-01 "b"\nlanes: 5 — 2026-01-02 "c"\n' >"$ST/owner-settings.md"
  run tick set lanes 6 --quote "six"
  [ "$status" -eq 0 ]
  [ "$(grep -c '^lanes:' "$ST/owner-settings.md")" -eq 1 ]
  [ "$(grep -c '^engines:' "$ST/owner-settings.md")" -eq 1 ]
  run tick set focus "milestone v2 — core" --quote "focus on v2 core"
  run tick get focus
  [ "$output" = "milestone v2 — core" ]
}

@test "get of an unset key exits 1" {
  run tick get nothing
  [ "$status" -eq 1 ]
  tick set lanes 4 --quote q
  run tick get nothing
  [ "$status" -eq 1 ]
}

@test "set and get refuse bad input with exit 2 and write nothing" {
  run tick set lanes 4
  [ "$status" -eq 2 ]
  run tick set lanes 4 --quote ""
  [ "$status" -eq 2 ]
  run tick set lanes $'4\n5' --quote q
  [ "$status" -eq 2 ]
  run tick set lanes 4 --quote $'a\nb'
  [ "$status" -eq 2 ]
  run tick set "bad key" 4 --quote q
  [ "$status" -eq 2 ]
  run tick set 1lanes 4 --quote q
  [ "$status" -eq 2 ]
  run tick set lanes --quote q
  [ "$status" -eq 2 ]
  run tick get
  [ "$status" -eq 2 ]
  run tick get "a b"
  [ "$status" -eq 2 ]
  run tick bogus
  [ "$status" -eq 2 ]
  run tick lint extra
  [ "$status" -eq 2 ]
  [ ! -e "$ST/owner-settings.md" ]
}

@test "list prints the settings as stored" {
  run tick list
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  tick set lanes 4 --quote q
  run tick list
  [ "$output" = 'lanes: 4 — 2026-09-27 "q"' ]
}

@test "init prints a one-line prompt under 200 characters and creates the files" {
  run tick init
  [ "$status" -eq 0 ]
  [ "${#output}" -lt 200 ]
  [[ "$output" != *$'\n'* ]]
  [[ "$output" == *"$ST/tick.md"* ]]
  [[ "$output" != *plugins/cache* ]]
  [ -s "$ST/tick.md" ]
  [ -f "$ST/owner-settings.md" ]
  [ -f "$ST/queue.md" ]
  [ -f "$ST/device-queue.md" ]
  [ "$(wc -l <"$ST/tick.md")" -le 60 ]
  run tick lint
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "init keeps an existing tick.md and existing queues; --force replaces tick.md" {
  mkdir -p "$ST"
  echo "my steps" >"$ST/tick.md"
  echo "#1 first" >"$ST/queue.md"
  run tick init
  [ "$status" -eq 0 ]
  [ "$(cat "$ST/tick.md")" = "my steps" ]
  [ "$(cat "$ST/queue.md")" = "#1 first" ]
  run tick init --force
  [ "$status" -eq 0 ]
  [ "$(grep -c "my steps" "$ST/tick.md" || true)" -eq 0 ]
  [ "$(cat "$ST/queue.md")" = "#1 first" ]
}

@test "init falls back to a short prompt for a long state path, and refuses a hopeless one" {
  # The padding that pushes the long form past 199 characters depends on BATS_TEST_TMPDIR's own
  # length, so the state dir is grown until init falls back: every prompt stays under 200.
  short="" pad=d
  while ((${#pad} < 200)); do
    export ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/$pad"
    run tick init
    [ "$status" -eq 0 ]
    [ "${#output}" -lt 200 ]
    if [[ "$output" == tick:* ]]; then short=$output; break; fi
    pad+=dddddddddd
  done
  [[ "$short" == "tick: follow "*"/tick.md first."* ]]
  export ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/$(printf 'e%.0s' {1..250})"
  run tick init
  [ "$status" -eq 3 ]
}

@test "queue add twice keeps one line; done removes it; absent is exit 1" {
  run tick queue add "#858 after #857 merges"
  [ "$status" -eq 0 ]
  run tick queue add "#858 after #857 merges"
  [ "$status" -eq 0 ]
  run tick queue add "#859"
  [ "$(grep -c '#858' "$ST/queue.md")" -eq 1 ]
  [ "$(wc -l <"$ST/queue.md")" -eq 2 ]
  run tick queue list
  [ "$output" = "$(printf '#858 after #857 merges\n#859')" ]
  run tick queue done "#858 after #857 merges"
  [ "$status" -eq 0 ]
  [ "$(cat "$ST/queue.md")" = "#859" ]
  run tick queue done "#858 after #857 merges"
  [ "$status" -eq 1 ]
  run tick queue done "#859"
  [ "$status" -eq 0 ]
  [ ! -s "$ST/queue.md" ]
  run tick queue done "#859"
  [ "$status" -eq 1 ]
}

@test "queue words join into one item and device-queue is a separate file" {
  run tick queue add "#7" after "#6"
  [ "$(cat "$ST/queue.md")" = "#7 after #6" ]
  run tick device-queue add "#7 abc123 ios: login"
  run tick device-queue add "#7 abc123 ios: login"
  [ "$(cat "$ST/device-queue.md")" = "#7 abc123 ios: login" ]
  run tick device-queue list
  [ "$output" = "#7 abc123 ios: login" ]
  run tick device-queue done "#7 abc123 ios: login"
  [ "$status" -eq 0 ]
  [ ! -s "$ST/device-queue.md" ]
  run tick device-queue done "#8"
  [ "$status" -eq 1 ]
}

@test "queue and device-queue refuse bad input with exit 2" {
  run tick queue
  [ "$status" -eq 2 ]
  run tick queue add
  [ "$status" -eq 2 ]
  run tick queue add "  "
  [ "$status" -eq 2 ]
  run tick queue add $'a\nb'
  [ "$status" -eq 2 ]
  run tick queue frob x
  [ "$status" -eq 2 ]
  run tick queue list extra
  [ "$status" -eq 2 ]
  run tick device-queue done
  [ "$status" -eq 2 ]
}

@test "lint flags a 61-line tick.md" {
  mkdir -p "$ST"
  for i in $(seq 1 61); do echo "step $i"; done >"$ST/tick.md"
  run tick lint
  [ "$status" -eq 1 ]
  [[ "$output" == *"61 lines"* ]]
  for i in $(seq 1 60); do echo "step $i"; done >"$ST/tick.md"
  run tick lint
  [ "$status" -eq 0 ]
}

@test "lint flags a dated log line" {
  mkdir -p "$ST"
  printf 'read owner-settings.md\n2026-12-03 tick: merged 3\n' >"$ST/tick.md"
  run tick lint
  [ "$status" -eq 1 ]
  [[ "$output" == *"tick.md:2: dated line"* ]]
}

@test "lint flags a setting that belongs in owner-settings.md" {
  mkdir -p "$ST"
  for s in "lanes: 6" "lanes = 6" "Run 6 lanes now" "engines: hive" "model: opus" "devices = ios"; do
    printf 'read owner-settings.md\n%s\n' "$s" >"$ST/tick.md"
    run tick lint
    [ "$status" -eq 1 ]
    [[ "$output" == *"tick.md:2: names a setting"* ]]
  done
}

@test "lint passes a clean short tick.md and warns when it is missing" {
  run tick lint
  [ "$status" -eq 1 ]
  [[ "$output" == *missing* ]]
  mkdir -p "$ST"
  printf '1. Stop check.\n2. Fill lanes up to the cap in owner-settings.md.\n3. Device checks: device-queue.md\n' >"$ST/tick.md"
  run tick lint
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "the tick.md that init writes passes lint" {
  run tick init
  [ "$status" -eq 0 ]
  run tick lint
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "no GitHub call is made" {
  tick init
  tick set lanes 4 --quote q
  tick queue add x
  tick lint
  [ ! -e "$BATS_TEST_TMPDIR/gh-calls" ]
}
