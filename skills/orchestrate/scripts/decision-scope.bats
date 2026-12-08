#!/usr/bin/env bats
# decision.sh scope changes (#448): record --kind scope prints the three-item checklist with the
# installed loops, apply refuses until prompts, hooks and memory are acknowledged, status says which
# changed, and a decision of any other kind is unaffected. Stubbed gh. Run: bats scripts/decision-scope.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  export ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state" ORCHESTRATE_NOW=1790510400 ORCHESTRATE_READ_SLEEP=0
  STATE="$ORCHESTRATE_STATE_DIR/o__r"
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  export CF="$BATS_TEST_TMPDIR/comment"
  cat >"$BATS_TEST_TMPDIR/bin/gh" <<'STUB'
#!/usr/bin/env bash
# issue comment stores its body; issue view returns it, so the readback finds the marker.
case "$*" in
  "issue view"*) jq -n --rawfile b "$CF" '{labels: [], comments: [{body: $b}]}' 2>/dev/null || echo '{"labels":[],"comments":[]}' ;;
  "issue comment"*) while [ $# -gt 0 ]; do [ "$1" = --body ] && printf '%s' "$2" >"$CF"; shift; done ;;
  *) : ;;
esac
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/gh"
}

d() { "$SCRIPTS/decision.sh" "$@" --repo o/r; }
scope() { run "$SCRIPTS/decision.sh" record --repo o/r --issue 7 --text "land only" --kind scope; }
install_loop() { printf '#!/bin/sh\n' >"$BATS_TEST_TMPDIR/tick"; "$SCRIPTS/loops.sh" install tick-loop "$BATS_TEST_TMPDIR/tick" --repo o/r >/dev/null; }

@test "record --kind scope prints the checklist and lists the installed loops" {
  install_loop
  scope
  [ "$status" -eq 0 ]
  [[ "$output" == *"scope change #7"* ]]
  [[ "$output" == *"- [ ] prompts:"* ]]
  [[ "$output" == *"loop tick-loop never"* ]]
  [[ "$output" == *"- [ ] hooks:"*"fast-forward-only sync"* ]]
  [[ "$output" == *"- [ ] memory:"* ]]
}

@test "with no loops installed the checklist lists none and still has three items" {
  scope
  [ "$status" -eq 0 ]
  [ "$(grep -c '^- \[ \]' <<<"$output")" -eq 3 ]
  [ "$(grep -c 'loop ' <<<"$output" || true)" -eq 0 ]
}

@test "apply refuses until every item is acknowledged, and names the missing ones" {
  scope
  run d apply --id 7
  [ "$status" -eq 6 ]
  [ "$output" = "scope #7 not applied; unacknowledged: prompts,hooks,memory" ]
  d ack --id 7 --item hooks --unchanged >/dev/null
  run d apply --id 7
  [ "$status" -eq 6 ]
  [ "$output" = "scope #7 not applied; unacknowledged: prompts,memory" ]
}

@test "ack each item, then apply succeeds and status says which were changed" {
  scope
  run d ack --id 7 --item prompts --note "tick prompt: no verification"
  [ "$status" -eq 0 ]
  [ "$output" = "acknowledged prompts on scope decision 7: changed" ]
  d ack --id 7 --item hooks --unchanged >/dev/null
  d ack --id 7 --item memory >/dev/null
  run d apply --id 7 --date 2026-12-08
  [ "$status" -eq 0 ]
  [ "$output" = "scope #7 applied (2026-12-08) changed: prompts,memory" ]
  run d status
  [ "$output" = "scope #7 applied prompts=changed hooks=unchanged memory=changed changed: prompts,memory" ]
}

@test "status of a pending decision names what is unacknowledged" {
  scope
  d ack --id 7 --item memory >/dev/null
  run d status --id 7
  [ "$status" -eq 0 ]
  [[ "$output" == *"scope #7 pending prompts=- hooks=- memory=changed changed: memory"* ]]
  [[ "$output" == *"scope #7 unacknowledged: prompts,hooks"* ]]
}

@test "status with no scope decisions says so" {
  run d status
  [ "$output" = "no scope decisions" ]
}

@test "ack, apply and status of an unknown scope decision are usage errors" {
  run d ack --id 9 --item hooks
  [ "$status" -eq 2 ]
  run d apply --id 9
  [ "$status" -eq 2 ]
  run d ack --id 7 --item bogus
  [ "$status" -eq 2 ]
  run d apply
  [ "$status" -eq 2 ]
  run d status --id x
  [ "$status" -eq 2 ]
}

@test "an unknown --kind is a usage error and a plain record prints no checklist and keeps no scope state" {
  run "$SCRIPTS/decision.sh" record --repo o/r --issue 7 --text t --kind other
  [ "$status" -eq 2 ]
  run "$SCRIPTS/decision.sh" record --repo o/r --issue 7 --text t
  [ "$status" -eq 0 ]
  [ "$output" = "recorded decision on 7" ]
  [ ! -e "$STATE/scope" ]
}

@test "decision.sh -h documents the scope commands" {
  run "$SCRIPTS/decision.sh" -h
  [[ "$output" == *"record --kind scope"* && "$output" == *"decision.sh apply --id N"* && "$output" == *"decision.sh ack --id N"* ]]
}
