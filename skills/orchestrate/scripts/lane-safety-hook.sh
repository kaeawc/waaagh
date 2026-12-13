#!/usr/bin/env bash
# PreToolUse hook wrapper that makes lane-safety.sh fail closed (#598). Wired by hooks/hooks.json in
# its place; reads the same JSON payload on stdin and runs lane-safety.sh (its sibling) on it.
#
# Usage: lane-safety-hook.sh < payload.json
# Claude Code reads a hook's exit 0 with no output as allow, and any exit but 0 or 2 as a
# non-blocking error: the call goes ahead. So a lane-safety.sh that cannot run (a bash syntax or
# runtime error, a crash) or runs wrong (a broken embedded awk program that leaves it judging
# nothing: exit 0, no output) would let every command through. This wrapper:
#   exit 0 from lane-safety.sh: its output (and stderr) passed through;
#   exit 2: the exit and stderr passed through (Claude Code blocks the call);
#   any other exit, a crash or no exit within 2 seconds of lane-safety.sh's own deadline
#   (WAAAGH_LANE_SAFETY_DEADLINE, 1-530 seconds, default 120): a PreToolUse ask naming the failure,
#   exit 0. On a loaded host a judgement can wait a long time for the processor, and short limits
#   turned read-only commands like `uptime` into asks that waited hours unattended (#702). The
#   self-check and the longest deadline together fit the 600-second timeout in hooks.json.
# Self-check: once per version of lane-safety.sh (cksum of its contents; it sources nothing) it runs
#   a canary, `rm -rf ~` with a fake HOME and state dir in a temp dir, which must be denied. A pass is
#   stamped as <state root>/lane-safety-canary/<cksum>-<size> (state root: $ORCHESTRATE_STATE_DIR,
#   default ~/.claude/orchestrate); after that a call costs the cksum and one file test. A failed
#   canary is not stamped (it runs again on the next call) and the call is asked: "the hook failed
#   its self-check". The canary has 60 seconds, or the call's own limit if that is shorter.
# Env: ORCHESTRATE_SCRIPTS_DIR (tests only): a directory whose executable lane-safety.sh runs in
#   place of the sibling one.
# Unchanged: WAAAGH_LANE_SAFETY=off exits 0 at once; without jq lane-safety.sh runs alone (its
#   "jq not found" message, exit 1); a tool lane-safety.sh does not judge gets no output.
# Exit: 0 (allow, or the decision on stdout); 1 no jq; 2 lane-safety.sh's exit 2, or bad usage: any
#   argument but -h.
set -uo pipefail

case "${1:-}" in
  -h | --help) awk 'NR == 1 { next } /^#/ { print; next } { exit }' "$0"; exit 0 ;;
  "") ;;
  *) echo "lane-safety-hook.sh: reads a hook payload on stdin; no arguments" >&2
    echo "Usage: lane-safety-hook.sh < payload.json" >&2; exit 2 ;;
esac
[[ "${WAAAGH_LANE_SAFETY:-on}" != off ]] || exit 0
here=${BASH_SOURCE[0]%/*}
[[ "$here" != "${BASH_SOURCE[0]}" ]] || here=.
script=$here/lane-safety.sh
# Tests put a broken copy of lane-safety.sh in ORCHESTRATE_SCRIPTS_DIR (_lib.sh's orch_run convention),
# so the real wrapper runs from the tree and coverage credits it.
[[ -z "${ORCHESTRATE_SCRIPTS_DIR:-}" || ! -x "$ORCHESTRATE_SCRIPTS_DIR/lane-safety.sh" ]] || script=$ORCHESTRATE_SCRIPTS_DIR/lane-safety.sh
command -v jq >/dev/null 2>&1 || exec "$script"

payload=""
IFS= read -r -d '' payload || true
wdir=""

# ask ID WHY: the fail-closed decision, in lane-safety.sh's own shape, ending [ID] (its stable rule
# id, #638); exit 0. Built without jq when jq
# itself is what broke (#598 review): the reason is cut to printable ASCII, no quote or backslash.
ask() {
  local r="lane safety: $2; approve only if you know the command is safe [$1]" o=""
  o=$(jq -cn --arg r "$r" '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "ask", permissionDecisionReason: $r}}' 2>/dev/null) || o=""
  # shellcheck disable=SC1003 # the tr set is a double quote and a backslash, not an escape
  if [[ "$o" != *'"permissionDecision":"ask"'* ]]; then r=$(LC_ALL=C tr -cd ' -~' <<<"$r" | tr -d '"\\'); o='{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"ask","permissionDecisionReason":"'"$r"'"}}'; fi
  printf '%s\n' "$o"
  exit 0
}
# first_err: the first line lane-safety.sh wrote to stderr, or "no message".
first_err() {
  local e=""
  IFS= read -r e <"$wdir/err" || true
  printf '%s' "${e:-no message}"
}

# bounded SECS INPUT CMD...: runs CMD with INPUT on stdin, stdout to $wdir/out and stderr to
# $wdir/err; rc is its exit, timedout yes when a watchdog killed it after SECS. The watchdog reads a
# pipe this shell holds open (fd 3): closing it ends the watchdog with no kill and no stray sleep.
watchdog() {
  local st=0
  read -r -t "$1" _ || st=$?
  ((st > 128)) || return 0
  : >"$wdir/to"
  # TERM first, so lane-safety.sh's own cleanup runs (its worker and watchdog); KILL if it lingers.
  kill -TERM "$2" 2>/dev/null || return 0
  read -r -t 1 _ || kill -KILL "$2" 2>/dev/null
}
bounded() {
  local secs=$1 input=$2 pid
  shift 2
  "$@" <<<"$input" >"$wdir/out" 2>"$wdir/err" &
  pid=$!
  exec 3> >(watchdog "$secs" "$pid" >/dev/null 2>&1)
  rc=0
  wait "$pid" || rc=$?
  exec 3>&-
  timedout=no
  if [[ -e "$wdir/to" ]]; then timedout=yes; fi
}

wdir=$(mktemp -d "${TMPDIR:-/tmp}/lane-safety-hook.XXXXXX" 2>/dev/null) || wdir=$(mktemp -d /tmp/lane-safety-hook.XXXXXX 2>/dev/null) || wdir=""
[[ -n "$wdir" ]] || ask ls-hook-tempdir "lane-safety-hook.sh could not make a temp dir, so lane-safety.sh did not run"
trap 'rm -rf "$wdir"' EXIT

# limit: lane-safety.sh's deadline for the call; check: the self-check's.
limit=${WAAAGH_LANE_SAFETY_DEADLINE:-120}
if ! [[ "$limit" =~ ^[1-9][0-9]{0,2}$ ]] || ((limit > 530)); then limit=120; fi
check=$((limit < 58 ? limit : 58))

# --- self-check, once per version of lane-safety.sh ----------------------------------------------
# The key covers this wrapper too, and which awk, jq and bash run them (#598 review): a stub awk
# put first on PATH after a stamp was written would otherwise judge nothing, unchecked.
key=$( { cat "$script" "${BASH_SOURCE[0]}"; command -v awk jq bash; } 2>/dev/null | cksum) || key=""
key=${key// /-}
stamps=${ORCHESTRATE_STATE_DIR:-${HOME:-/nonexistent}/.claude/orchestrate}/lane-safety-canary
if [[ -z "$key" || ! -e "$stamps/$key" ]]; then
  mkdir -p "$wdir/c/home" "$wdir/c/state"
  cp=$(jq -cn --arg d "$wdir/c/home" '{tool_name: "Bash", tool_input: {command: "rm -rf ~"}, cwd: $d}')
  bounded $((check + 2)) "$cp" env -u WAAAGH_LANE_ROOT -u WAAAGH_LANE_FORBID -u WAAAGH_LANE_ALLOW -u WAAAGH_LANE_TEMP \
    -u WAAAGH_PROTECTED_PATHS -u CDPATH HOME="$wdir/c/home" ORCHESTRATE_STATE_DIR="$wdir/c/state" \
    WAAAGH_LANE_SAFETY_DEADLINE="$check" "$script"
  out=""
  IFS= read -r -d '' out <"$wdir/out" || true
  if [[ $timedout == yes ]]; then why="it did not finish in $((check + 2)) seconds"
  elif ((rc != 0)); then why="exit $rc: $(first_err)"
  elif [[ -z "$out" ]]; then why="exit 0, no output"
  elif [[ "$out" != *'"permissionDecision":"deny"'* ]]; then why="exit 0, not denied: $out"
  else why=""; fi
  [[ -z "$why" ]] || ask ls-hook-selfcheck "the hook failed its self-check (lane-safety.sh did not deny rm -rf ~ with a fake HOME: $why); lane-safety.sh may be broken"
  if [[ -n "$key" ]] && mkdir -p "$stamps" 2>/dev/null; then : >"$stamps/$key" 2>/dev/null || true; fi
fi

# --- the call -------------------------------------------------------------------------------------
# lane-safety.sh's own deadline is 2 seconds inside the wrapper's, so it ends itself.
bounded $((limit + 2)) "$payload" env WAAAGH_LANE_SAFETY_DEADLINE="$limit" "$script"
if [[ $timedout == yes ]]; then ask ls-hook-timeout "lane-safety.sh did not finish in $((limit + 2)) seconds"; fi
case $rc in
  0 | 2)
    out="" err=""
    IFS= read -r -d '' out <"$wdir/out" || true
    IFS= read -r -d '' err <"$wdir/err" || true
    [[ -z "$out" ]] || printf '%s' "$out"
    [[ -z "$err" ]] || printf '%s' "$err" >&2
    exit "$rc" ;;
  *) ask ls-hook-failed "lane-safety.sh failed (exit $rc: $(first_err))" ;;
esac
