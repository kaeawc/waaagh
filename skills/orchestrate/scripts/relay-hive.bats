#!/usr/bin/env bats
# Self-test for relay.sh's Hive relay (#455): send --hive, hive-ack over saved hive_follow /
# hive_get_session_messages answers (testdata/hive: follow-*.txt in hive_follow's plain-text digest
# format, messages-*.json in hive_get_session_messages's JSON), check's resend-once rule, resend and the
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
  run R hive-ack --session session-w1 --follow "$FX/follow-acked.txt"
  [ "$status" -eq 0 ]
  [ "$output" = "r1 acked" ]
  [ "$(state_of r1)" = acked ]
  run R say --id r1
  [[ "$output" == "r1 acknowledged by hive:session-w1"* ]]
  run R hive-ack --session session-w1 --follow "$FX/follow-acked.txt"
  [ "$status" -eq 0 ]
  [ "$(state_of r1)" = acked ]
}

@test "hive-ack reads the real follow digest: tools and notice lines count, our own you: line is not proof" {
  R send --hive session-w5 --intent steer --text "Check the environment." >/dev/null
  run R hive-ack --session session-w5 --follow "$FX/follow-notices.txt"
  [ "$status" -eq 0 ]
  [ "$output" = "r1 queued (no worker reply shows it)" ]
  run R hive-ack --session session-w5 --follow "$FX/follow-notices.txt" --after 0
  [ "$status" -eq 0 ]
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

@test "resend on a Hive row from the old relay.sh (no intent, no count) steers once with no arithmetic error" {
  mkdir -p "$STATE/relay"
  printf 'r1\thive:session-w8\tqueued\t1794096000\t1794096000\t\tRebase on main.\t\n' >"$STATE/relay.tsv"
  printf 'Rebase on main.\n' >"$STATE/relay/r1.txt"
  export ORCHESTRATE_NOW=$((1794096000 + 31 * 60))
  run R resend --id r1
  [ "$status" -eq 0 ]
  [[ "$output" != *"syntax error"* ]]
  [ "$(jq -r '.intent' <<<"${lines[1]#hive_message_session }")" = steer ]
  [ "$(awk -F'\t' '{ print $9, $10 }' "$STATE/relay.tsv")" = "steer 1" ]
  run R resend --id r1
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
  run R hive-ack --session session-w3 --follow "$FX/follow-cursor-jump.txt"
  [ "$status" -eq 6 ]
  [[ "$output" == *$'cursor-jump\thive:session-w3\tafter=60\tshown-through=51\t'*"hive_get_session_messages {sessionId: \"session-w3\", after: 51, limit: 9}"* ]]
  printf 'Fix CI — session-w3\n[RUNNING] o/r\nafter=70\n' >"$BATS_TEST_TMPDIR/empty.txt"
  run R hive-ack --session session-w3 --follow "$BATS_TEST_TMPDIR/empty.txt" --after 60
  [ "$status" -eq 6 ]
  [[ "$output" == *"shown-through=60"*"limit: 10"* ]]
  run R hive-ack --session session-w3 --follow "$BATS_TEST_TMPDIR/empty.txt"
  [ "$status" -eq 0 ]
  run R hive-ack --session session-w3 --follow "$FX/follow-more.txt"
  [ "$status" -eq 6 ]
  [[ "$output" == *$'cursor-jump\thive:session-w3\tafter=51\tshown-through=51\tthe digest was cut short (more activity: call again)'* ]]
  run R hive-ack --session session-w1 --follow "$FX/follow-acked.txt"
  [ "$status" -eq 0 ]
}

@test "hive_get_session_messages: hasMore true is a partial page (exit 6); messages with no sequence never jump" {
  R send --hive session-w6 --intent steer --text "Fix the log." >/dev/null
  run R hive-ack --session session-w6 --follow "$FX/messages-partial.json" --after 3
  [ "$status" -eq 6 ]
  [ "${lines[0]}" = "r1 acked" ]
  [[ "${lines[1]}" == $'cursor-jump\thive:session-w6\tlatest=120\tshown-through=5\ta partial page (hasMore: true)'*'after: 5}'* ]]
  printf '%s\n' '{"after": 12, "messages": [{"id": "m11", "role": "assistant", "content": "working"}, {"id": "m12", "role": "assistant", "content": "more"}]}' >"$BATS_TEST_TMPDIR/noseq.json"
  run R hive-ack --session session-w6 --follow "$BATS_TEST_TMPDIR/noseq.json" --after 10
  [ "$status" -eq 0 ]
  [[ "$output" != *cursor-jump* ]]
}

@test "hive-ack takes DONE with evidence from the worker and refuses unreadable or bad input" {
  R send --hive session-w4 --intent steer --text "Open the PR." >/dev/null
  printf 'Open the PR — session-w4\nSince message 2:\n  worker: DONE r1 https://github.com/o/r/pull/9.\nafter=3\n' >"$BATS_TEST_TMPDIR/done.json"
  run R hive-ack --session session-w4 --follow "$BATS_TEST_TMPDIR/done.json"
  [ "$status" -eq 0 ]
  [ "$output" = "r1 done" ]
  [ "$(awk -F'\t' '$1 == "r1" { print $8 }' "$STATE/relay.tsv")" = "https://github.com/o/r/pull/9" ]
  run R hive-ack --session session-w4 --follow "$BATS_TEST_TMPDIR/missing.json"
  [ "$status" -eq 2 ]
  printf 'not an answer\n' >"$BATS_TEST_TMPDIR/bad.json"
  run R hive-ack --session session-w4 --follow "$BATS_TEST_TMPDIR/bad.json"
  [ "$status" -eq 2 ]
  printf '{"digest": []}\n' >"$BATS_TEST_TMPDIR/other.json"
  run R hive-ack --session session-w4 --follow "$BATS_TEST_TMPDIR/other.json"
  [ "$status" -eq 2 ]
  run R hive-ack --session session-w4 --follow "$BATS_TEST_TMPDIR/done.json" --after x
  [ "$status" -eq 2 ]
}

@test "only a worker line that starts with DONE rN plus a URL, #N or SHA is done; a promise, a clip or a negation is not" {
  for i in 1 2 3 4; do R send --hive session-w7 --intent steer --text "task $i" >/dev/null; done
  jq -n '{after: 10, hasMore: false, latestSequence: 14, messages: [
    {sequence: 11, role: "assistant", content: "Understood. I will reply DONE r1 with the PR URL once finished."},
    {sequence: 12, role: "assistant", content: "DONE r2 with the PR URL soon"},
    {sequence: 13, role: "assistant", content: "Finished. DONE r3 …"},
    {sequence: 14, role: "assistant", content: "I cannot ACK r4 yet: blocked."}]}' >"$BATS_TEST_TMPDIR/loose.json"
  run R hive-ack --session session-w7 --follow "$BATS_TEST_TMPDIR/loose.json"
  [ "$status" -eq 0 ]
  [ "$output" = $'r1 delivered\nr2 delivered\nr3 delivered\nr4 delivered' ]
  [ "$(awk -F'\t' '{ printf "%s", $8 }' "$STATE/relay.tsv")" = "" ]
  {
    printf 'Four tasks — session-w7\nSince message 14:\n'
    printf '  worker: DONE r1 #12\n'
    printf '  worker:   DONE r2: 0a1b2c3d\n'
    printf '  worker: DONE r3 https://github.com/o/r/pull/…\n'
    printf '  worker: ACK r4, unblocked now.\n'
    printf 'after=18\n'
  } >"$BATS_TEST_TMPDIR/strict.txt"
  run R hive-ack --session session-w7 --follow "$BATS_TEST_TMPDIR/strict.txt"
  [ "$status" -eq 0 ]
  [ "$output" = $'r1 done\nr2 done\nr3 delivered (no worker reply shows it)\nr4 acked' ]
  [ "$(awk -F'\t' '$8 != "" { print $1 "=" $8 }' "$STATE/relay.tsv" | tr '\n' ' ')" = "r1=#12 r2=0a1b2c3d " ]
}

@test "hive-guard resume allows only an archived session, Hive's one resumable status" {
  run "$SCRIPTS/relay.sh" hive-guard resume --state archived
  [ "$status" -eq 0 ]
  [ "$output" = "resume allowed: the session is archived" ]
  for s in starting running ready canceling failed idle completed; do
    run "$SCRIPTS/relay.sh" hive-guard resume --state "$s"
    [ "$status" -eq 3 ]
    [[ "$output" == *"resumes only an archived session"* ]]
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
