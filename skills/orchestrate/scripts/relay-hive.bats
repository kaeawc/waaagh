#!/usr/bin/env bats
# Self-test for relay.sh's Hive relay (#455): send --hive, hive-ack over saved hive_follow /
# hive_get_session_messages answers (testdata/hive), check's resend-once rule, resend and the
# hive-guard resume / launch checks. relay.sh never calls Hive or GitHub. Run: bats relay-hive.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  FX="$SCRIPTS/testdata/hive"
  export ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state" ORCHESTRATE_NOW=1794096000 # 2026-11-08
  STATE="$ORCHESTRATE_STATE_DIR/o__r"
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  printf '#!/usr/bin/env bash\necho "unexpected gh call: $*" >&2; exit 9\n' >"$BATS_TEST_TMPDIR/bin/gh"
  chmod +x "$BATS_TEST_TMPDIR/bin/gh"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
}

R() { "$SCRIPTS/relay.sh" "$1" --repo o/r "${@:2}"; }
state_of() { awk -F'\t' -v id="$1" '$1 == id { print $3 }' "$STATE/relay.tsv"; }

@test "send --hive records a queued message and prints the exact hive_message_session call" {
  run R send --hive session-w1 --intent steer --state running --ref 12 --text "Use the REST path."
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = r1 ]
  [[ "${lines[1]}" == "hive_message_session {"* ]]
  call=${lines[1]#hive_message_session }
  [ "$(jq -r '.to' <<<"$call")" = session-w1 ]
  [ "$(jq -r '.intent' <<<"$call")" = steer ]
  [ "$(jq -r 'keys | join(",")' <<<"$call")" = "intent,text,to" ]
  diff <(jq -r '.text' <<<"$call") "$STATE/relay/r1.txt"
  [ "$(state_of r1)" = queued ]
  [ "$(awk -F'\t' '{ print $2, $6, $9, $10 }' "$STATE/relay.tsv")" = "hive:session-w1 #12 steer 0" ]
  run R send --hive session-w1 --to triage --intent steer --text x
  [ "$status" -eq 2 ]
  run R send --hive session-w1 --intent nudge --text x
  [ "$status" -eq 2 ]
  run R send --to triage --intent steer --text x
  [ "$status" -eq 2 ]
}

@test "queue is refused for an idle or completed worker, before anything is recorded" {
  run R send --hive session-w2 --intent queue --state idle --text "Also fix the docs."
  [ "$status" -eq 3 ]
  [[ "$output" == *"never reads a queued message"* ]]
  run R send --hive session-w2 --intent queue --state completed --text "Also fix the docs."
  [ "$status" -eq 3 ]
  [ ! -s "$STATE/relay.tsv" ]
  run R send --hive session-w2 --intent queue --state running --text "Then the docs."
  [ "$status" -eq 0 ]
  [ "$(state_of r1)" = queued ]
}

@test "a steer acknowledged in a saved follow answer moves to acked; the echoed body is not proof" {
  R send --hive session-w1 --intent steer --text "Use the REST path." >/dev/null
  run R hive-ack --session session-w1 --follow "$FX/follow-acked.json"
  [ "$status" -eq 0 ]
  [ "$output" = "r1 acked" ]
  [ "$(state_of r1)" = acked ]
  run R say --id r1
  [[ "$output" == "r1 acknowledged by hive:session-w1"* ]]
  run R hive-ack --session session-w1 --follow "$FX/follow-acked.json"
  [ "$status" -eq 0 ]
  [ "$(state_of r1)" = acked ]
}

@test "a queued message to an idle worker stays queued, and check names it after its window" {
  R send --hive session-w2 --intent steer --state idle --text "Rebase on main." >/dev/null
  run R hive-ack --session session-w2 --follow "$FX/messages-idle.json"
  [ "$status" -eq 0 ]
  [ "$output" = "r1 queued (no worker reply shows it)" ]
  [ "$(state_of r1)" = queued ]
  run R check
  [ "$status" -eq 0 ]
  ORCHESTRATE_NOW=$((1794096000 + 31 * 60)) run R check
  [ "$status" -eq 4 ]
  [ "$output" = $'overdue-ack\tr1\thive:session-w2\tqueued\t31m\tRebase on main.\tresend-once: relay.sh resend --id r1' ]
}

@test "resend applies the resend-once rule: one resend restarts the window, the next is refused" {
  R send --hive session-w2 --intent steer --text "Rebase on main." >/dev/null
  export ORCHESTRATE_NOW=$((1794096000 + 31 * 60))
  run R resend --id r1
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = r1 ]
  call=${lines[1]#hive_message_session }
  [[ "$(jq -r '.text' <<<"$call")" == "Same as before (r1); ignore duplicates of it."*"Rebase on main."* ]]
  [ "$(jq -r '.intent' <<<"$call")" = steer ]
  run R check
  [ "$status" -eq 0 ]
  ORCHESTRATE_NOW=$((1794096000 + 62 * 60)) run R check
  [ "$status" -eq 4 ]
  [[ "$output" == *$'\t'"resent-once: tell the owner it may be stuck" ]]
  run R resend --id r1
  [ "$status" -eq 3 ]
  [[ "$output" == *"resent once already"* ]]
  R send --to triage --text "not hive" >/dev/null
  run R resend --id r2
  [ "$status" -eq 3 ]
  run R resend --id r9
  [ "$status" -eq 3 ]
}

@test "an unconfirmed- duplicate is reported once; a worker naming the id marks it delivered" {
  R send --hive session-w2 --intent steer --text "Rebase on main." >/dev/null
  run R hive-ack --session session-w2 --follow "$FX/messages-dup.json"
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = $'duplicate\tunconfirmed-msg-12\tr1\thive:session-w2\tHive delivered it again; the worker may act on it twice, do not resend' ]
  [ "${lines[1]}" = "r1 delivered" ]
  [ "${#lines[@]}" -eq 2 ]
  [ "$(state_of r1)" = delivered ]
  run R hive-ack --session session-w2 --follow "$FX/messages-dup.json"
  [ "$status" -eq 0 ]
  [ "$(grep -c '^duplicate' <<<"$output" || true)" -eq 0 ]
}

@test "an after cursor that jumped past messages the digest did not show is flagged with exit 6" {
  run R hive-ack --session session-w3 --follow "$FX/follow-cursor-jump.json"
  [ "$status" -eq 6 ]
  [[ "$output" == *$'cursor-jump\thive:session-w3\tafter=60\tshown-through=51\t'*"hive_get_session_messages {sessionId: \"session-w3\", after: 51, limit: 9}"* ]]
  printf '{"after": 70, "digest": []}\n' >"$BATS_TEST_TMPDIR/empty.json"
  run R hive-ack --session session-w3 --follow "$BATS_TEST_TMPDIR/empty.json" --after 60
  [ "$status" -eq 6 ]
  [[ "$output" == *"shown-through=60"*"limit: 10"* ]]
  run R hive-ack --session session-w1 --follow "$FX/follow-acked.json"
  [ "$status" -eq 0 ]
}

@test "hive-ack takes DONE with evidence from the worker and refuses unreadable or bad input" {
  R send --hive session-w4 --intent steer --text "Open the PR." >/dev/null
  printf '%s\n' '[{"seq": 3, "role": "agent", "text": "DONE r1 https://github.com/o/r/pull/9"}]' >"$BATS_TEST_TMPDIR/done.json"
  run R hive-ack --session session-w4 --follow "$BATS_TEST_TMPDIR/done.json"
  [ "$status" -eq 0 ]
  [ "$output" = "r1 done" ]
  [ "$(awk -F'\t' '$1 == "r1" { print $8 }' "$STATE/relay.tsv")" = "https://github.com/o/r/pull/9" ]
  run R hive-ack --session session-w4 --follow "$BATS_TEST_TMPDIR/missing.json"
  [ "$status" -eq 2 ]
  printf 'not json\n' >"$BATS_TEST_TMPDIR/bad.json"
  run R hive-ack --session session-w4 --follow "$BATS_TEST_TMPDIR/bad.json"
  [ "$status" -eq 2 ]
  run R hive-ack --session session-w4 --follow "$BATS_TEST_TMPDIR/done.json" --after x
  [ "$status" -eq 2 ]
}

@test "hive-guard resume allows only completed or expired runs" {
  run "$SCRIPTS/relay.sh" hive-guard resume --state completed
  [ "$status" -eq 0 ]
  run "$SCRIPTS/relay.sh" hive-guard resume --state expired
  [ "$status" -eq 0 ]
  for s in running idle needs-input; do
    run "$SCRIPTS/relay.sh" hive-guard resume --state "$s"
    [ "$status" -eq 3 ]
    [[ "$output" == *"only on completed or expired runs"* ]]
  done
  run "$SCRIPTS/relay.sh" hive-guard resume
  [ "$status" -eq 2 ]
  run "$SCRIPTS/relay.sh" hive-guard
  [ "$status" -eq 2 ]
}

@test "hive-guard launch on a 409 says to list the workers before a new attempt number" {
  run "$SCRIPTS/relay.sh" hive-guard launch --conflict "$FX/launch-409.json"
  [ "$status" -eq 3 ]
  [[ "$output" == *"waaagh-o-r-455-1 was already used"* ]]
  [[ "$output" == *"List the workers first (hive_workers"* ]]
  [[ "$output" == *"new attempt number (waaagh-o-r-455-2)"* ]]
  printf 'HTTP 409: Idempotency-Key was already used\n' >"$BATS_TEST_TMPDIR/raw409.txt"
  run "$SCRIPTS/relay.sh" hive-guard launch --conflict "$BATS_TEST_TMPDIR/raw409.txt"
  [ "$status" -eq 3 ]
  [[ "$output" == *"List the workers first"* ]]
  run "$SCRIPTS/relay.sh" hive-guard launch --conflict "$FX/launch-ok.json"
  [ "$status" -eq 0 ]
  [ "$output" = "no idempotency conflict in $FX/launch-ok.json" ]
  run "$SCRIPTS/relay.sh" hive-guard launch --conflict "$BATS_TEST_TMPDIR/none.json"
  [ "$status" -eq 2 ]
}
