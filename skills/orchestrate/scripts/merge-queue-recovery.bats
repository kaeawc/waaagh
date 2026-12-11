#!/usr/bin/env bats
# Self-test for merge-queue.sh, recovery paths: main health refreshed each pass, a PR lagging the pushed
# head, the admin path, a lost merge answer, a retried item already merged, a transient lookup failure.
# Real git against a local bare origin, stubbed gh; setup in merge_queue_setup.bash.
# Run: bats scripts/merge-queue-recovery.bats

load merge_queue_setup

@test "main health is refreshed each pass: fresh red is reported and written, stale red is cleared by green evidence" {
  wt a
  enqueue a
  mkdir -p "$ORCHESTRATE_STATE_DIR/o__r"; echo "red old" >"$ORCHESTRATE_STATE_DIR/o__r/MAIN_RED"
  echo '[{"workflowName":"CI","status":"completed","conclusion":"failure","headSha":"bbbbbbbbbbbb","databaseId":2,"createdAt":"2026-09-27T02:00:00Z"}]' >"$FX/runs.json"
  run mqr run-once
  [ "$status" -eq 0 ]
  [[ "$output" == *"main: red bbbbbbbbb"* ]]
  [[ "$(head -1 "$ORCHESTRATE_STATE_DIR/o__r/MAIN_RED")" == "red bbbbbbbbb"* ]]
  [ "$(outcome a)" = merged ]   # a red main stops nothing (forward-fix.md)
  echo '[{"workflowName":"CI","status":"completed","conclusion":"success","headSha":"cccccccccccc","databaseId":3,"createdAt":"2026-09-27T03:00:00Z"}]' >"$FX/runs.json"
  run mqr run-once
  [ "$status" -eq 0 ]
  [[ "$output" == *"main: green ccccccccc"* ]]
  [ ! -f "$ORCHESTRATE_STATE_DIR/o__r/MAIN_RED" ]
}

@test "a PR that does not yet show the pushed head is waiting, then merges at the exact head" {
  wt a
  enqueue a
  echo 1111111111111111111111111111111111111111 >"$FX/stale-head"
  run mqr run-once
  [ "$(outcome a)" = waiting ]
  [[ "$output" == *"PR 5 shows head 111111111"* ]]
  rm "$FX/stale-head"
  run mqr run-once
  [ "$(outcome a)" = merged ]
  grep -q "match-head-commit $(git -C "$BATS_TEST_TMPDIR/a" rev-parse HEAD)" "$FX/calls"
}

@test "the admin path in the queue is limited to the named checks" {
  wt a
  enqueue a
  echo '[{"name":"build","conclusion":"SUCCESS"},{"name":"sim","conclusion":"FAILURE"}]' >"$FX/checks.json"
  export MERGE_QUEUE_ADMIN_EVIDENCE="sim: known flake" MERGE_QUEUE_ADMIN_CHECKS=sim ORCHESTRATE_FAST_PATH_OVER=0
  echo '[{"isResolved":false,"isOutdated":false}]' >"$FX/threads.json"
  run mqr run-once
  [ "$(outcome a)" = blocked ]
  run ! grep -q 'pr merge' "$FX/calls"
  echo '[]' >"$FX/threads.json"
  mqr retry a
  run mqr run-once
  [ "$(outcome a)" = merged ]
  grep -q -- '--admin' "$FX/calls"
}

@test "a merge whose answer was lost is confirmed on the next pass, without a new push, PR or merge" {
  wt a
  wt b
  enqueue a
  enqueue b a
  echo no-readback >"$FX/merge-mode"
  run mqr run-once
  [ "$(outcome a)" = waiting ]
  [[ "$output" == *"merge outcome unknown"* ]]
  [[ "$output" == *"b: blocked on a"* ]]
  rm "$FX/merge-mode"; : >"$FX/calls"
  run mqr run-once
  [ "$(outcome a)" = merged ]
  [[ "$output" == *"a: merged (PR 5 (confirmed on re-check))"* ]]
  [ "$(outcome b)" = merged ]
  # a needed one read; the only merge in this pass was b's.
  [ "$(grep -c 'pr merge' "$FX/calls")" -eq 1 ]
}

@test "a retried item whose PR was already merged at that head is confirmed, not reopened" {
  wt a
  enqueue a
  MERGE_QUEUE_CHECK_CMD='exit 1' run mqr run-once
  [ "$(outcome a)" = checkfail ]
  git -C "$BATS_TEST_TMPDIR/a" push -q origin a
  # Someone merged it meanwhile: no open PR, a merged one at this exact head.
  jq -n --arg h "$(git -C "$BATS_TEST_TMPDIR/a" rev-parse HEAD)" '[{number: 9, headRefOid: $h}]' >"$FX/merged-prs.json"
  echo '[]' >"$FX/open-override"
  mqr retry a
  sed -i.bak 's/^  "pr list"\*--head\*) /  "pr list"*--head*) [ -f "$FX\/open-override" ] \&\& { cat "$FX\/open-override"; exit 0; }; /' "$BATS_TEST_TMPDIR/bin/gh"
  run mqr run-once
  [ "$(outcome a)" = merged ]
  [[ "$output" == *"PR 9 (already merged at"* ]]
  run ! grep -q 'pr create' "$FX/calls"
  ! grep -q 'pr merge' "$FX/calls"
}

@test "an item whose known PR carries superseded-candidate is held before any fetch, base merge or push (#578)" {
  wt a
  enqueue a
  mkdir -p "$ORCHESTRATE_STATE_DIR/o__r/merge-queue"
  echo 5 >"$ORCHESTRATE_STATE_DIR/o__r/merge-queue/a.pr"
  # The PR view answers with the label while $FX/sup exists.
  awk 'NR == 1 { print; next } !d && /^echo "\$all" >>/ { print; print "case \"$all\" in \"pr view\"*) [ ! -f \"$FX/sup\" ] || { echo '"'"'{\"state\":\"OPEN\",\"labels\":[{\"name\":\"superseded-candidate\"}]}'"'"'; exit 0; } ;; esac"; d = 1; next } { print }' \
    "$BATS_TEST_TMPDIR/bin/gh" >"$BATS_TEST_TMPDIR/gh.new"
  mv "$BATS_TEST_TMPDIR/gh.new" "$BATS_TEST_TMPDIR/bin/gh"; chmod +x "$BATS_TEST_TMPDIR/bin/gh"
  touch "$FX/sup"
  run mqr run-once
  [ "$status" -eq 0 ]
  [ "$(outcome a)" = held ]
  [[ "$(sed -n 2p "$ORCHESTRATE_STATE_DIR/o__r/merge-queue/a.outcome")" == "PR 5 carries the superseded-candidate label "* ]]
  run grep -c 'pr merge\|pr list' "$FX/calls"
  [ "$output" = 0 ]
  run git -C "$BATS_TEST_TMPDIR/origin.git" rev-parse -q --verify refs/heads/a
  [ "$status" -ne 0 ]
  # The owner closes the other PR or removes the label: the next pass goes on, no retry needed.
  rm "$FX/sup"
  run mqr run-once
  [ "$(outcome a)" = merged ]
}

# known_pr_view JSON: the stubbed `gh pr view` answers JSON for the item's known PR 5.
known_pr_view() {
  mkdir -p "$ORCHESTRATE_STATE_DIR/o__r/merge-queue"
  echo 5 >"$ORCHESTRATE_STATE_DIR/o__r/merge-queue/a.pr"
  awk -v j="$1" 'NR == 1 { print; next } !d && /^echo "\$all" >>/ { print; print "case \"$all\" in \"pr view\"*) echo '"'"'" j "'"'"'; exit 0 ;; esac"; d = 1; next } { print }' \
    "$BATS_TEST_TMPDIR/bin/gh" >"$BATS_TEST_TMPDIR/gh.new"
  mv "$BATS_TEST_TMPDIR/gh.new" "$BATS_TEST_TMPDIR/bin/gh"; chmod +x "$BATS_TEST_TMPDIR/bin/gh"
}

@test "a known PR the owner closed as a duplicate is final: not held by its stale label, nothing pushed or opened (#578 review, #590)" {
  wt a
  enqueue a
  known_pr_view '{"state":"CLOSED","labels":[{"name":"superseded-candidate"}]}'
  run mqr run-once
  [ "$status" -eq 0 ]
  [ "$(outcome a)" = error ]
  [ "$(sed -n 2p "$ORCHESTRATE_STATE_DIR/o__r/merge-queue/a.outcome")" = "PR 5 closed without merging as a duplicate (superseded-candidate); re-enqueue under a new id to open a new one" ]
  run grep -c 'pr list\|pr create\|pr merge' "$FX/calls"
  [ "$output" = 0 ]
  run git -C "$BATS_TEST_TMPDIR/origin.git" rev-parse -q --verify refs/heads/a
  [ "$status" -ne 0 ]
}

@test "a known PR closed without merging is final: no fetch, push or new PR, and retry finds it closed again (#590)" {
  wt a
  enqueue a
  known_pr_view '{"state":"CLOSED","labels":[]}'
  run mqr run-once
  [ "$status" -eq 0 ]
  [[ "$output" == *"a: error (PR 5 closed without merging; re-enqueue under a new id to open a new one)"* ]]
  run grep -c 'pr list\|pr create\|pr merge' "$FX/calls"
  [ "$output" = 0 ]
  run git -C "$BATS_TEST_TMPDIR/origin.git" rev-parse -q --verify refs/heads/a
  [ "$status" -ne 0 ]
  run mqr retry a
  run mqr run-once
  [ "$(outcome a)" = error ]
  run grep -c 'pr create' "$FX/calls"
  [ "$output" = 0 ]
}

@test "a known PR merged with the superseded-candidate label still on it is merged, not held (#578 review)" {
  wt a
  enqueue a
  known_pr_view '{"state":"MERGED","labels":[{"name":"superseded-candidate"}]}'
  run mqr run-once
  [ "$status" -eq 0 ]
  [ "$(outcome a)" = merged ]
  [ "$(sed -n 2p "$ORCHESTRATE_STATE_DIR/o__r/merge-queue/a.outcome")" = "PR 5 (confirmed on re-check)" ]
  run grep -c 'pr list\|pr merge' "$FX/calls"
  [ "$output" = 0 ]
}

@test "a transient lookup failure parks one item as waiting and the pass goes on" {
  wt a
  wt b
  enqueue a
  enqueue b
  touch "$FX/list-fails-a"
  run mqr run-once
  [ "$status" -eq 0 ]
  [ "$(outcome a)" = waiting ]
  [[ "$output" == *"a: waiting (PR lookup failed (transient))"* ]]
  [ "$(outcome b)" = merged ]
  rm "$FX/list-fails-a"
  run mqr run-once
  [ "$(outcome a)" = merged ]
}
