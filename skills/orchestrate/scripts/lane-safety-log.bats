#!/usr/bin/env bats
# Lane safety rule ids and decision log (#638): every ask and deny reason ends with a stable
# [ls-...] id, each id in the scripts is documented in lane-safety.md (and each documented id is
# used), and every judged call appends one scrubbed TSV line that rotates at a size cap.

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  T=$BATS_TEST_TMPDIR
  export HOME="$T/home" WAAAGH_LANE_TEMP="$T/scratch" ORCHESTRATE_STATE_DIR="$T/state"
  unset CDPATH ANDROID_HOME ANDROID_SDK_ROOT WAAAGH_LANE_ROOT WAAAGH_LANE_ALLOW WAAAGH_PROTECTED_PATHS \
    WAAAGH_LANE_SAFETY ANDROID_SERIAL WAAAGH_LANE_SAFETY_LOG WAAAGH_LANE_SAFETY_LOG_MAX
  mkdir -p "$HOME" "$T/scratch" "$T/main"
  git -C "$T/main" init -q
  git -C "$T/main" commit -q --allow-empty -m init
  git -C "$T/main" worktree add -q "$T/lane" -b lane
  LANE="$T/lane" MAIN="$T/main"
  register_lane "$LANE"
  LOG="$T/state/lane-safety/decisions.tsv"
}

decide() {
  local payload
  payload=$(jq -cn --arg c "$1" --arg d "${2:-$LANE}" '{tool_name: "Bash", tool_input: {command: $c}, cwd: $d}')
  run "$SCRIPTS/lane-safety.sh" <<<"$payload"
  [ "$status" -eq 0 ]
}
reason() { jq -r '.hookSpecificOutput.permissionDecisionReason' <<<"$output"; }
# field N [LINE]: the Nth tab-separated field of the log's last line (or line LINE).
field() { awk -F'\t' -v n="$1" -v l="${2:-0}" '{ last = $n; if (NR == l) { print $n; exit } } END { if (!l) print last }' "$LOG"; }

@test "reasons end with their rule ids" {
  decide "rm -rf ~" "$MAIN"
  [[ "$(reason)" == *"protected path $HOME [ls-protected]" ]]
  decide "pkill node"
  [[ "$(reason)" == *"[ls-kill-name]" ]]
  decide "rm -rf $MAIN/x"
  [[ "$(reason)" == *"outside the lane worktree $LANE and temp dirs [ls-delete-outside]"* ]]
}

@test "a silenced destructive command keeps its ask and names the rewrite" {
  decide "rm -rf $LANE/x >/dev/null"
  [ "$(jq -r .hookSpecificOutput.permissionDecision <<<"$output")" = ask ]
  [[ "$(reason)" == *"drop 2>/dev/null, >/dev/null or || true so a failure shows [ls-silenced]"* ]]
}

@test "each call appends one line: ts, decision, ids, lane, sha, command" {
  decide "ls" "$MAIN"
  decide "rm -rf ~; pkill x" "$MAIN"
  decide "rm -rf $LANE/x >/dev/null"
  [ "$(wc -l <"$LOG")" -eq 3 ]
  [[ "$(field 1 1)" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$ ]]
  [ "$(field 2 1)" = allow ]
  [ "$(field 3 1)" = - ]
  [ "$(field 4 1)" = outside ]
  [ "$(field 5 1)" = "$(printf '%s' ls | sha256sum | cut -d' ' -f1)" ]
  [ "$(field 6 1)" = ls ]
  [ "$(field 2 2)" = deny ]
  [ "$(field 3 2)" = ls-protected,ls-kill-name ]
  [ "$(field 2 3)" = ask ]
  [ "$(field 3 3)" = ls-silenced ]
  [ "$(field 4 3)" = "$LANE" ]
  [ "$(awk -F'\t' '{ print NF }' "$LOG" | sort -u)" = 6 ]
}

@test "an allow in a linked worktree logs - as its lane, never looked up; a refusal there logs what it found (#707)" {
  decide "uptime"
  [ "$(field 2)" = allow ]
  [ "$(field 4)" = - ]
  rm -f "$ORCHESTRATE_STATE_DIR/o__r/lanes.tsv"
  decide "uptime"
  [ "$(field 2)" = allow ]
  [ "$(field 4)" = - ]
  decide "rm -rf $MAIN/x"
  [ "$(field 2)" = ask ]
  [ "$(field 4)" = outside ]
  decide "uptime" "$MAIN"
  [ "$(field 4)" = outside ]
}

@test "the logged command is scrubbed of secrets, tabs and newlines" {
  decide $'GH_TOKEN=ghp_abc123 curl -H "Authorization: Bearer xyz" https://u:pw@h/x --password hunter2\nls\tx' "$MAIN"
  run field 6
  [[ "$output" != *ghp_abc123* && "$output" != *xyz* && "$output" != *pw@* && "$output" != *hunter2* ]]
  [[ "$output" == *"GH_TOKEN=[REDACTED]"*"Authorization: [REDACTED]"*"--password [REDACTED] ls x" ]]
  decide "rm -rf token_cache d2" "$MAIN"
  [ "$(field 6)" = "rm -rf token_cache d2" ]
}

@test "credentials without a token shape are scrubbed too (#694 review)" {
  decide 'curl -u alice:hunter2 -H "Authorization: token abc123def" -H "X-Api-Key: zzz999" https://x' "$MAIN"
  run field 6
  [[ "$output" != *hunter2* && "$output" != *abc123def* && "$output" != *zzz999* ]]
  [[ "$output" == *"-u alice:[REDACTED] -H \"Authorization: [REDACTED]\" -H \"X-Api-Key: [REDACTED]\""* ]]
  decide "docker login -p hunter2 ghcr.io && sshpass -p pw2 ssh h && mysql -ps3cret db" "$MAIN"
  run field 6
  [[ "$output" != *hunter2* && "$output" != *pw2* && "$output" != *s3cret* ]]
  decide "mkdir -p /tmp/x && git push -u origin main" "$MAIN"
  [ "$(field 6)" = "mkdir -p /tmp/x && git push -u origin main" ]
  # A quoted password after USER: (second #694 review)
  decide 'curl -u alice:"hunter2" u; curl -u alice:"pa ss" v; curl --user bob:'"'"'pw3'"'"' w' "$MAIN"
  run field 6
  [[ "$output" != *hunter2* && "$output" != *"pa ss"* && "$output" != *pw3* ]]
  [[ "$output" == *"-u alice:[REDACTED] u; curl -u alice:[REDACTED] v; curl --user bob:[REDACTED] w"* ]]
}

@test "the log is private, and a relative log setting still logs (#694 review)" {
  decide "ls" "$MAIN"
  [ "$(stat -c %a "$LOG" 2>/dev/null || stat -f %Lp "$LOG")" = 600 ]
  [ "$(stat -c %a "${LOG%/*}" 2>/dev/null || stat -f %Lp "${LOG%/*}")" = 700 ]
  rm -rf "$T/state/lane-safety"
  WAAAGH_LANE_SAFETY_LOG=rel/d.tsv decide "ls" "$MAIN"
  [ "$(wc -l <"$LOG")" -eq 1 ]
}

@test "the log rotates past its size cap and can be moved or turned off" {
  export WAAAGH_LANE_SAFETY_LOG_MAX=200
  for i in 1 2 3 4 5; do decide "ls $i" "$MAIN"; done
  [ -f "$LOG.1" ]
  [ "$(wc -c <"$LOG")" -lt 400 ]
  WAAAGH_LANE_SAFETY_LOG="$T/elsewhere/d.tsv" decide "ls" "$MAIN"
  [ "$(wc -l <"$T/elsewhere/d.tsv")" -eq 1 ]
  rm -rf "$T/state/lane-safety"
  WAAAGH_LANE_SAFETY_LOG=off decide "rm -rf ~" "$MAIN"
  [ ! -e "$LOG" ]
}

@test "an unwritable log changes no decision" {
  mkdir -p "$T/state"; : >"$T/state/lane-safety"
  decide "rm -rf ~" "$MAIN"
  [[ "$(reason)" == *"[ls-protected]" ]]
  decide "ls" "$MAIN"
  [ -z "$output" ]
}

@test "the deadline's fail-closed decision is logged as ls-deadline" {
  WAAAGH_LANE_SAFETY_TEST_STALL=3 WAAAGH_LANE_SAFETY_DEADLINE=1 decide "ls"
  [[ "$(reason)" == *"[ls-deadline]" ]]
  [ "$(field 3)" = ls-deadline ]
  [ "$(field 2)" = deny ]
}

@test "every rule id in the scripts is documented, and every documented id is used" {
  used=$(grep -ohE '(deny|ask|lane_deny|glob_refuse|log_decision "\$d") ls-[a-z0-9-]+|\[ls-[a-z0-9-]+\]' \
    "$SCRIPTS/lane-safety.sh" "$SCRIPTS/lane-safety-hook.sh" | grep -oE 'ls-[a-z0-9-]+' | sort -u)
  docs=$(grep -oE '^\| `ls-[a-z0-9-]+`' "$SCRIPTS/../lane-safety.md" | grep -oE 'ls-[a-z0-9-]+' | sort -u)
  [ -n "$used" ]
  diff <(printf '%s\n' "$used") <(printf '%s\n' "$docs")
  # Every decision call carries an id: none passes a message straight after the function name.
  bare=$(perl -ne 'print "$.: $_" if !/^\s*#/ && /(^|[^A-Za-z_#])(deny|ask|lane_deny|glob_refuse) "(?!\$1")/' "$SCRIPTS/lane-safety.sh")
  [ -z "$bare" ] || { echo "decision calls without a rule id: $bare"; return 1; }
  bare=$(perl -ne 'print "$.: $_" if !/^\s*#/ && /(^|[^A-Za-z_#-])ask "/' "$SCRIPTS/lane-safety-hook.sh")
  [ -z "$bare" ] || { echo "wrapper asks without a rule id: $bare"; return 1; }
}
