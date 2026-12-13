#!/usr/bin/env bats
# review-ledger.sh check --findings FILE (#668): the header validation record runs on a ship's
# findings (input-meaning, and the callers section when the meaning changed), with no side
# effects. Same exit code (6) and message as record's incomplete ship. No gh calls.
# Run: bats scripts/review-ledger-check.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  export ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state" ORCHESTRATE_NOW=1790510400
  ST="$ORCHESTRATE_STATE_DIR/o__r"; mkdir -p "$ST"
  F="$BATS_TEST_TMPDIR/findings.md"
}

rl() { "$SCRIPTS/review-ledger.sh" "$1" --repo o/r "${@:2}"; }
state_snapshot() { (cd "$ORCHESTRATE_STATE_DIR" && find . -type f -exec cksum {} + | sort; find . | sort); }

@test "check passes unchanged headers, and changed headers with a caller" {
  printf 'input-meaning: unchanged\n\nNo findings.\n' >"$F"
  run rl check --findings "$F"
  [ "$status" -eq 0 ]
  printf 'input-meaning: changed\n\n## Callers of changed functions\n- `a.sh:3` -> `f`: ok\n' >"$F"
  run rl check --findings "$F" --verdict ship
  [ "$status" -eq 0 ]
}

@test "check with input-meaning changed and no callers section exits 6 with record's message" {
  printf 'input-meaning: changed\n\n## Findings\nNo findings.\n' >"$F"
  run rl check --findings "$F"
  [ "$status" -eq 6 ]
  [[ "$output" == *"incomplete ship: input meaning changed but no Callers of changed functions section"* ]]
}

@test "check with an empty callers section exits 6" {
  printf 'input-meaning: changed\n\n## Callers of changed functions\n\n## Findings\nNone.\n' >"$F"
  run rl check --findings "$F"
  [ "$status" -eq 6 ]
  [[ "$output" == *"the Callers of changed functions section lists no caller"* ]]
}

@test "check with no input-meaning line exits 6" {
  printf 'No findings.\n' >"$F"
  run rl check --findings "$F"
  [ "$status" -eq 6 ]
  [[ "$output" == *"incomplete ship: no input-meaning: changed|unchanged line"* ]]
}

@test "check usage: --findings is required, a bad verdict is refused, an unreadable file exits 4" {
  run rl check
  [ "$status" -eq 2 ]
  printf 'input-meaning: unchanged\n' >"$F"
  run rl check --findings "$F" --verdict maybe
  [ "$status" -eq 2 ]
  run rl check --findings "$BATS_TEST_TMPDIR/missing.md"
  [ "$status" -eq 4 ]
}

@test "check of a non-ship verdict passes, as record does not check its headers" {
  printf 'No findings.\n' >"$F"
  run rl check --findings "$F" --verdict fix-first
  [ "$status" -eq 0 ]
}

@test "check leaves the state dir untouched, passing or failing" {
  printf 'input-meaning: changed\n' >"$F"
  rl record --pr 4 --verdict fix-first --head abc >/dev/null
  before=$(state_snapshot)
  run rl check --findings "$F"
  [ "$status" -eq 6 ]
  printf 'input-meaning: unchanged\n' >"$F"
  run rl check --findings "$F"
  [ "$status" -eq 0 ]
  [ "$(state_snapshot)" = "$before" ]
  rm -rf "$ORCHESTRATE_STATE_DIR"
  run rl check --findings "$F"
  [ "$status" -eq 0 ]
  [ ! -e "$ORCHESTRATE_STATE_DIR" ]
}

@test "record still records the same inputs as before: complete ship, incomplete ship" {
  printf 'input-meaning: changed\n' >"$F"
  run rl record --pr 5 --verdict ship --head abc --findings "$F"
  [ "$status" -eq 6 ]
  [[ "$output" == *"error: incomplete ship: input meaning changed but no Callers of changed functions section"*"(roles/review.md); PR 5 stays held"* ]]
  [ "$(rl latest --pr 5 | cut -f3)" = incomplete ]
  printf 'input-meaning: unchanged\n' >"$F"
  run rl record --pr 5 --verdict ship --head abc --findings "$F"
  [ "$status" -eq 0 ]
  [ "$(rl latest --pr 5 | cut -f3)" = ship ]
}
