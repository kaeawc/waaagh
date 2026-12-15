#!/usr/bin/env bats
# lane-safety-hook.sh, the PreToolUse wrapper that makes lane-safety.sh fail closed (#598): a copy
# with a bash syntax error, a broken awk program (exit 0, no output: allow) or exit 1 gives an ask;
# the real script's deny and allow pass through unchanged; the self-check canary runs once per
# version of lane-safety.sh. Each test runs the real wrapper on its own copy of lane-safety.sh
# (ORCHESTRATE_SCRIPTS_DIR), so coverage credits the wrapper.
# Run: bats lane-safety-hook.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  T=$BATS_TEST_TMPDIR
  D="$T/scripts"
  mkdir -p "$D" "$T/home/Library" "$T/work"
  cp "$SCRIPTS/lane-safety.sh" "$D/"
  export HOME="$T/home" ORCHESTRATE_SCRIPTS_DIR="$D" ORCHESTRATE_STATE_DIR="$T/state" WAAAGH_LANE_TEMP="$T/scratch"
  unset CDPATH ANDROID_HOME ANDROID_SDK_ROOT WAAAGH_LANE_ROOT WAAAGH_LANE_ALLOW WAAAGH_LANE_FORBID \
    WAAAGH_PROTECTED_PATHS WAAAGH_LANE_SAFETY WAAAGH_LANE_SAFETY_DEADLINE TMPDIR
  STAMPS="$ORCHESTRATE_STATE_DIR/lane-safety-canary"
}

payload() { jq -cn --arg c "$1" --arg d "$T/work" '{tool_name: "Bash", tool_input: {command: $c}, cwd: $d}'; }
# hook CMD: the wrapper on a Bash payload; out is its stdout, rc its exit (stderr in $T/err).
hook() {
  rc=0
  out=$("$SCRIPTS/lane-safety-hook.sh" <<<"$(payload "$1")" 2>"$T/err") || rc=$?
}
decision() { jq -r '.hookSpecificOutput.permissionDecision' <<<"$out"; }
reason() { jq -r '.hookSpecificOutput.permissionDecisionReason' <<<"$out"; }
# stamp: mark the copy's current version as having passed the canary, so the call path runs alone.
# The key is the wrapper's: both scripts and which awk, jq and bash run them.
stamp() {
  local k
  k=$( { cat "$D/lane-safety.sh" "$SCRIPTS/lane-safety-hook.sh"; command -v awk jq bash; } | cksum)
  mkdir -p "$STAMPS"
  : >"$STAMPS/${k// /-}"
}
# count_canary: lines the instrumented copy logged for canary runs (HOME under the wrapper's temp).
count_canary() { if [ -f "$T/canary.log" ]; then wc -l <"$T/canary.log" | tr -d ' '; else echo 0; fi; }
# instrument: the copy logs each run whose HOME is the canary's fake home.
instrument() {
  awk -v lf="$T/canary.log" '{ print } /^set -euo pipefail$/ && !done {
      print "[[ \"${HOME:-}\" != */c/home ]] || echo canary >>\"" lf "\""; done = 1 }' \
    "$D/lane-safety.sh" >"$D/x" && mv "$D/x" "$D/lane-safety.sh" && chmod +x "$D/lane-safety.sh"
  [ "$(grep -c 'echo canary' "$D/lane-safety.sh")" -eq 1 ]
}

@test "a copy with a bash syntax error gives ask through the self-check (#598)" {
  awk '{ print } /^lane_main\(\) \{$/ { print "  then fi" }' "$D/lane-safety.sh" >"$D/x"
  mv "$D/x" "$D/lane-safety.sh"; chmod +x "$D/lane-safety.sh"
  # Before #598: exit 2 and a bash message, no decision.
  run bash -c '"$1" <<<"$2"' _ "$D/lane-safety.sh" "$(payload 'rm -rf ~')"
  [ "$status" -eq 2 ]
  for c in 'rm -rf ~' 'ls'; do
    hook "$c"
    [ "$rc" -eq 0 ]
    [ "$(decision)" = ask ]
    [[ "$(reason)" == *"failed its self-check"*"exit 2"* ]]
  done
  [ ! -e "$STAMPS" ]
}

@test "a copy whose awk program is broken allows silently alone and gives ask through the canary (#598)" {
  # A comment with two apostrophes inside the tokenizer's single-quoted awk program: bash still
  # parses the script, but the awk program it hands over is broken.
  awk -v ins="  # the hook's mark, the shell's too" '{ print } f { print ins; f = 0 } /^tokenize\(\) \{$/ { f = 1 }' \
    "$D/lane-safety.sh" >"$D/x"
  mv "$D/x" "$D/lane-safety.sh"; chmod +x "$D/lane-safety.sh"
  [ "$(grep -c "the hook's mark" "$D/lane-safety.sh")" -eq 1 ]
  bash -n "$D/lane-safety.sh"
  # Before #598: exit 0 and no output, which Claude Code reads as allow, for rm -rf ~ itself.
  run bash -c '"$1" <<<"$2" 2>/dev/null' _ "$D/lane-safety.sh" "$(payload 'rm -rf ~')"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  hook 'rm -rf ~'
  [ "$rc" -eq 0 ]
  [ "$(decision)" = ask ]
  [[ "$(reason)" == *"failed its self-check"*"exit 0, no output"* ]]
}

@test "a copy that exits 1 gives ask naming the exit (#598)" {
  awk '{ print } /^payload=\$\(cat\)$/ { print "echo broken-at-runtime >&2; exit 1" }' "$D/lane-safety.sh" >"$D/x"
  mv "$D/x" "$D/lane-safety.sh"; chmod +x "$D/lane-safety.sh"
  [ "$(grep -c broken-at-runtime "$D/lane-safety.sh")" -eq 1 ]
  stamp   # past the self-check: the call's own exit is what is judged
  hook 'ls'
  [ "$rc" -eq 0 ]
  [ "$(decision)" = ask ]
  [[ "$(reason)" == *"lane-safety.sh failed (exit 1: broken-at-runtime)"* ]]
  # Unstamped, the self-check catches it first.
  rm -rf "$STAMPS"
  hook 'ls'
  [ "$(decision)" = ask ]
  [[ "$(reason)" == *"failed its self-check"*"exit 1"* ]]
}

@test "a copy that never finishes gives ask within the canary's time (#598)" {
  printf '#!/usr/bin/env bash\nexec sleep 30\n' >"$D/lane-safety.sh"
  export WAAAGH_LANE_SAFETY_DEADLINE=4
  s=$SECONDS
  hook 'ls'
  [ "$rc" -eq 0 ]
  [ "$(decision)" = ask ]
  [[ "$(reason)" == *"did not finish in 6 seconds"* ]]
  if [[ ":${SHELLOPTS:-}:" != *:xtrace:* ]]; then ((SECONDS - s <= 9)); fi
}

@test "a judgement slowed by host load past 8 seconds still answers, not ask (simee stalls)" {
  # After the canary, the copy answers rm -rf ~ at once and takes 9 seconds over anything else, as
  # lane-safety.sh did on a loaded host for `uptime`. Before: "did not finish in 6 seconds", an ask.
  printf '#!/usr/bin/env bash\ncase "$(cat)" in *"rm -rf ~"*) printf %%s %s ;; *) sleep 9 ;; esac\n' \
    "'{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"deny\",\"permissionDecisionReason\":\"x\"}}'" >"$D/lane-safety.sh"
  chmod +x "$D/lane-safety.sh"
  hook 'uptime'
  [ "$rc" -eq 0 ]
  [ -z "$out" ]
}

@test "lane-safety.sh gets 120 seconds, or what WAAAGH_LANE_SAFETY_DEADLINE says up to 530 (#702)" {
  printf '#!/usr/bin/env bash\necho "$WAAAGH_LANE_SAFETY_DEADLINE" >>"%s"\nexit 2\n' "$T/limits" >"$D/lane-safety.sh"
  chmod +x "$D/lane-safety.sh"
  stamp
  hook 'ls'
  for v in 300 530 531 0 x; do WAAAGH_LANE_SAFETY_DEADLINE=$v hook 'ls'; done
  [ "$(paste -sd ' ' "$T/limits")" = "120 300 530 120 120 120" ]
  # The self-check (60) and the longest call (532) fit the timeout Claude Code gives the hook.
  (($(jq '.hooks.PreToolUse[].hooks[] | select(.command | endswith("/lane-safety-hook.sh")).timeout' "$SCRIPTS/../../../hooks/hooks.json") >= 595))
}

@test "exit 2 passes through with its stderr (#598)" {
  awk '{ print } /^payload=\$\(cat\)$/ { print "echo blocked-by-hook >&2; exit 2" }' "$D/lane-safety.sh" >"$D/x"
  mv "$D/x" "$D/lane-safety.sh"; chmod +x "$D/lane-safety.sh"
  stamp
  hook 'ls'
  [ "$rc" -eq 2 ]
  [ -z "$out" ]
  grep -q blocked-by-hook "$T/err"
}

@test "the real script's deny and allow pass through unchanged (#598)" {
  want=$("$D/lane-safety.sh" <<<"$(payload 'rm -rf ~')" 2>/dev/null)
  [[ "$want" == *'"permissionDecision":"deny"'* ]]
  hook 'rm -rf ~'
  [ "$rc" -eq 0 ]
  [ "$out" = "$want" ]
  hook 'pkill -f gradle'
  [ "$(decision)" = deny ]
  hook 'ls -la'
  [ "$rc" -eq 0 ]
  [ -z "$out" ]
}

@test "the canary runs once per version: cached, and an edit to lane-safety.sh runs it again (#598)" {
  instrument
  hook 'ls'
  [ "$rc" -eq 0 ]
  [ -z "$out" ]
  [ "$(count_canary)" -eq 1 ]
  [ "$(find "$STAMPS" -type f | wc -l | tr -d ' ')" -eq 1 ]
  hook 'rm -rf ~'
  [ "$(decision)" = deny ]
  hook 'ls'
  [ "$(count_canary)" -eq 1 ]
  echo '# an edit' >>"$D/lane-safety.sh"
  hook 'ls'
  [ -z "$out" ]
  [ "$(count_canary)" -eq 2 ]
  [ "$(find "$STAMPS" -type f | wc -l | tr -d ' ')" -eq 2 ]
  hook 'ls'
  [ "$(count_canary)" -eq 2 ]
}

@test "off, other tools, no jq and bad arguments behave as lane-safety.sh does (#598)" {
  instrument
  out=$(WAAAGH_LANE_SAFETY=off "$SCRIPTS/lane-safety-hook.sh" <<<"$(payload 'rm -rf ~')")
  [ -z "$out" ]
  [ "$(count_canary)" -eq 0 ]
  out=$("$SCRIPTS/lane-safety-hook.sh" <<<'{"tool_name":"Read","tool_input":{"file_path":"/etc/x"},"cwd":"/"}')
  [ -z "$out" ]
  # No jq: lane-safety.sh's own message and exit 1, as before.
  mkdir -p "$T/bin"
  ln -s "$(command -v bash)" "$T/bin/bash"
  run env PATH="$T/bin" "$SCRIPTS/lane-safety-hook.sh" <<<"$(payload 'rm -rf ~')"
  [ "$status" -eq 1 ]
  [[ "$output" == *"lane-safety.sh: jq not found; lane safety not enforced"* ]]
  run "$SCRIPTS/lane-safety-hook.sh" --no-such-flag </dev/null
  [ "$status" -eq 2 ]
  [[ "$output" == *"Usage: lane-safety-hook.sh"* ]]
}

@test "a broken jq still gives ask, built without jq (#598 review)" {
  mkdir -p "$T/bin"
  printf '#!/bin/sh\necho "dyld: Library not loaded" >&2\nexit 127\n' >"$T/bin/jq"
  chmod +x "$T/bin/jq"
  local p
  p=$(payload 'rm -rf ~')
  rc=0
  out=$(PATH="$T/bin:$PATH" "$SCRIPTS/lane-safety-hook.sh" <<<"$p" 2>"$T/err") || rc=$?
  [ "$rc" -eq 0 ]
  [ "$(decision)" = ask ]
  [[ "$(reason)" == *"failed its self-check"* ]]
}

@test "a stamp does not cover a different awk put first on PATH: the canary runs again and asks (#598 review)" {
  stamp
  mkdir -p "$T/bin"
  printf '#!/bin/sh\nexit 0\n' >"$T/bin/awk"
  chmod +x "$T/bin/awk"
  local p
  p=$(payload 'rm -rf ~')
  rc=0
  out=$(PATH="$T/bin:$PATH" "$SCRIPTS/lane-safety-hook.sh" <<<"$p" 2>"$T/err") || rc=$?
  [ "$rc" -eq 0 ]
  [ "$(decision)" = ask ]
  [[ "$(reason)" == *"failed its self-check"* ]]
}

@test "through the wrapper, a deadline whose lane lookup hangs still denies in a known lane, not ask (#707 review)" {
  local lane="$T/lane" fifo="$ORCHESTRATE_STATE_DIR/a-hang/lanes.tsv"
  git -C "$T/work" init -q
  git -C "$T/work" commit -q --allow-empty -m init
  git -C "$T/work" worktree add -q "$lane" -b lane
  register_lane "$lane"
  # A lanes.tsv read before the lane's own row that never answers: the deadline handler's own lookup
  # (the worker never needed one for uptime) blocks on it for good, as a slow one does on a loaded host.
  mkdir -p "${fifo%/*}"
  mkfifo "$fifo"
  stamp
  rc=0
  out=$(WAAAGH_LANE_SAFETY_TEST_STALL=30 WAAAGH_LANE_SAFETY_DEADLINE=2 "$SCRIPTS/lane-safety-hook.sh" \
    <<<"$(jq -cn --arg d "$lane" '{tool_name: "Bash", tool_input: {command: "uptime"}, cwd: $d}')" 2>"$T/err") || rc=$?
  # Let the blocked reader finish, so nothing outlives the test.
  exec 5<>"$fifo"
  exec 5>&-
  [ "$rc" -eq 0 ]
  [ "$(decision)" = deny ]
  [[ "$(reason)" == *"[ls-deadline]"* ]]
  # The lookup it gave up on is killed without a job line on the hook's stderr.
  [ ! -s "$T/err" ]
  [ "$(awk -F'\t' 'END { print $2 "|" $3 "|" $4 }' "$ORCHESTRATE_STATE_DIR/lane-safety/decisions.tsv")" = "deny|ls-deadline|$lane" ]
}

@test "a set -u crash while reading the forbidden roots gives ask, never allow (#644 review)" {
  local p
  mkdir -p "$ORCHESTRATE_STATE_DIR" "$HOME/repo"
  printf '%s\n' '~/repo' >"$ORCHESTRATE_STATE_DIR/lane-forbidden"
  p=$(jq -cn --arg c "echo x > $HOME/repo/f" --arg d "$T/work" '{tool_name: "Bash", tool_input: {command: $c}, cwd: $d, agent_id: "agent-5"}')
  out=$("$SCRIPTS/lane-safety-hook.sh" <<<"$p")
  [ "$(decision)" = deny ]
  # A copy that sets vars_moved only after the roots are read: subst_word crashes under set -u,
  # which must end the check (ask), not drop the root (allow).
  sed 's/^sw="" vars_moved=" "$/sw=""/' "$SCRIPTS/lane-safety.sh" >"$D/lane-safety.sh"
  [ "$(grep -c '^sw=""$' "$D/lane-safety.sh")" -eq 1 ]
  stamp
  out=$("$SCRIPTS/lane-safety-hook.sh" <<<"$p")
  [ "$(decision)" = ask ]
  [[ "$(reason)" == *"exit 1"* ]]
}
