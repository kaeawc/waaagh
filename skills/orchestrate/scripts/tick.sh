#!/usr/bin/env bash
# The tick file and the owner's standing settings (#456): a recurring tick prompt is one line that
# points at <state dir>/tick.md; the rules stay short and the owner's changes replace a line, never
# stack overrides. Files, all in <state dir> (campaign.sh path):
#   tick.md             the tick's steps, at most about 60 lines (SKILL.md "Tick file")
#   owner-settings.md   one line per standing setting: `key: VALUE — YYYY-MM-DD "owner words"`
#   queue.md            next work in order with its gate, one line per item
#   device-queue.md     post-merge device checks, one line per item
#
# Usage: tick.sh <init|set|get|list|queue|device-queue|lint> [--repo OWNER/REPO] [options]
#   init [--force]
#     Write a tick.md skeleton (the campaign loop with this repository's commands) unless one
#     exists (--force replaces it), create empty owner-settings.md, queue.md and device-queue.md
#     when absent, and print the one-line cron or /loop prompt: under 200 characters, pointing at
#     tick.md by absolute path, never at the plugin cache.
#   set KEY VALUE --quote "OWNER WORDS"
#     Replace the KEY line of owner-settings.md in place (a new key goes at the end; a second line
#     for a key is never added, and older duplicates are dropped) with
#     `key: VALUE — YYYY-MM-DD "OWNER WORDS"`, written atomically. KEY is a case-insensitive
#     identifier (letters, digits, '_' and '-', starting with a letter), stored lowercase. --quote
#     is required; no newline in VALUE or the quote.
#   get KEY            print KEY's VALUE (exit 1 when unset)
#   list               print owner-settings.md as stored
#   queue add ITEM | done ITEM | list
#   device-queue add ITEM | done ITEM | list
#     One line per item in queue.md or device-queue.md. add keeps one line per item (a repeat is
#     a no-op); done removes the exact line (exit 1 when it is not there). ITEM may be several
#     words; no newline.
#   lint
#     Warn, one `warn: ...` stdout line each, when tick.md: passes 60 lines; has a line with an
#     ISO date (YYYY-MM-DD: a dated log line, which belongs in tick.log); names a setting that
#     belongs in owner-settings.md (`lane`, `lanes`, `engine(s)`, `model(s)` or `device(s)`
#     followed by `:` or `=`, or `N lanes`; heuristics, case-insensitive); or is missing.
# Exit: 0 ok (lint: clean) | 1 not found (get, queue done) or lint warnings | 2 usage |
#       3 the state dir path leaves no room for a prompt under 200 characters
set -euo pipefail
# This script's directory with no subshell or dirname process: every script start pays for it (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"
# Only orch_repo may ask GitHub (no --repo given): a one-off, low-priority read.
orch_gh_priority low

usage() { orch_usage >&2; exit 2; }
bad() { echo "tick.sh: $1" >&2; exit 2; }
cmd=${1:-}
case "$cmd" in
  init | set | get | list | queue | device-queue | lint) shift ;;
  -h | --help) orch_usage; exit 0 ;;
  *) usage ;;
esac
repo="" quote="" quote_set=no force=no
args=()
while (($#)); do
  case "$1" in
    --repo) [[ $# -ge 2 ]] || bad "--repo needs a value"; repo=$2; shift 2 ;;
    --quote) [[ $# -ge 2 ]] || bad "--quote needs a value"; quote=$2; quote_set=yes; shift 2 ;;
    --force) force=yes; shift ;;
    -h | --help) orch_usage; exit 0 ;;
    -*) bad "unknown argument: $1" ;;
    *) args+=("$1"); shift ;;
  esac
done
nl=$'\n'
cr=$'\r'
one_line() { [[ "$2" != *"$nl"* && "$2" != *"$cr"* ]] || bad "$1 must be one line"; }
key_ok() { [[ "$1" =~ ^[A-Za-z][A-Za-z0-9_-]*$ ]] || bad "KEY is an identifier (letters, digits, '_' and '-'): $1"; }

# Validate before any repository lookup or state write.
sub="" item=""
case "$cmd" in
  init | list | lint) ((${#args[@]} == 0)) || bad "$cmd takes no argument: ${args[0]}" ;;
  get) ((${#args[@]} == 1)) || bad "get needs KEY"; key_ok "${args[0]}" ;;
  set)
    ((${#args[@]} == 2)) || bad "set needs KEY VALUE --quote \"OWNER WORDS\""
    key_ok "${args[0]}"
    [[ "$quote_set" == yes && -n "$quote" ]] || bad "set needs --quote \"OWNER WORDS\" (the owner's own words)"
    [[ -n "${args[1]}" ]] || bad "VALUE is empty"
    one_line VALUE "${args[1]}"; one_line "--quote" "$quote" ;;
  queue | device-queue)
    sub=${args[0]:-}
    [[ "$sub" == add || "$sub" == "done" || "$sub" == list ]] || bad "$cmd needs add ITEM, done ITEM or list"
    if [[ "$sub" == list ]]; then ((${#args[@]} == 1)) || bad "$cmd list takes no item"; fi
    if [[ "$sub" != list ]]; then ((${#args[@]} >= 2)) || bad "$cmd $sub needs ITEM"; item="${args[*]:1}"; fi
    if [[ "$sub" != list ]]; then [[ -n "${item// /}" ]] || bad "ITEM is empty"; one_line ITEM "$item"; fi ;;
esac

repo=$(orch_repo "$repo")
state=$(orch_state_dir "$repo")
tick="$state/tick.md" settings="$state/owner-settings.md"
if [[ "$cmd" == queue ]]; then qfile="$state/queue.md"; else qfile="$state/device-queue.md"; fi

# The one-line prompt. About 150 characters; the short form when a long state path would pass 199.
prompt_line() {
  local p="$repo campaign tick: follow $tick (read it first). One status line unless something changed."
  if ((${#p} > 199)); then p="tick: follow $tick first. One status line unless changed."; fi
  ((${#p} <= 199)) || { echo "tick.sh: the state dir path is too long for a one-line prompt: $tick" >&2; exit 3; }
  echo "$p"
}

skeleton() {
  cat <<EOF
# Tick for $repo

Read owner-settings.md first: it holds the owner's current standing settings, one line each.
Do not stack overrides here. A changed rule replaces its line there (tick.sh set).
SCRIPTS is the orchestrate skill's scripts directory; the repository is $repo.

1. Stop check: "\$SCRIPTS/campaign.sh" status --repo $repo. paused=yes: launch nothing, report.
   wrap_up=on: no new work; still fix red main and merge ready PRs.
2. Default branch: "\$SCRIPTS/main-health.sh" --repo $repo. Red: one lane owns the main-red
   issue (forward-fix.md); merging never stops for it.
3. Merge: "\$SCRIPTS/pr-ready.sh" --repo $repo --delta. READY rows go to the merge bot,
   conflicts to the rebase bot, failing or feedback-blocked PRs to the PR doctor.
4. Plan: "\$SCRIPTS/issues-ranked.sh" --repo $repo --skip-in-pr when the plan is stale.
5. Verify: verification_due=yes in the campaign.sh status: one batch over what merged.
6. Fill lanes up to the cap in owner-settings.md. Claim each with
   "\$SCRIPTS/lane-claim.sh" add. Next work and its gates: queue.md.
7. Device checks: device-queue.md, one line each. Report its length. Never copy them here.
8. Report only what changed, in the order of reporting.md; one line when nothing changed.
   History goes to tick.log, never back into this file or the prompt.

Repository commands (build, test, verify): add a few lines here, nothing else.
EOF
}

# atomic_put FILE: replace FILE with stdin (temp file beside it, then rename).
atomic_put() {
  local t
  t=$(mktemp "$1.XXXXXX")
  cat >"$t"
  mv "$t" "$1"
}

case "$cmd" in
  init)
    if [[ -f "$tick" && "$force" == no ]]; then echo "tick.sh: kept the existing $tick (--force replaces it)" >&2; fi
    if [[ ! -f "$tick" || "$force" == yes ]]; then skeleton | atomic_put "$tick"; fi
    for f in "$settings" "$state/queue.md" "$state/device-queue.md"; do
      if [[ ! -f "$f" ]]; then : >"$f"; fi
    done
    prompt_line ;;
  set)
    key=$(printf '%s' "${args[0]}" | tr '[:upper:]' '[:lower:]')
    now="" iso=""
    orch_now_into now
    orch_iso_into iso "$now"
    entry="$key: ${args[1]} — ${iso:0:10} \"$quote\""
    touch "$settings"
    NEW="$entry" awk -v k="$key" '
      BEGIN { new = ENVIRON["NEW"] }
      { i = index($0, ":") }
      i > 0 && tolower(substr($0, 1, i - 1)) == k { if (!done) { print new; done = 1 } next }
      { print }
      END { if (!done) print new }' "$settings" | atomic_put "$settings"
    echo "$entry" ;;
  get)
    key=$(printf '%s' "${args[0]}" | tr '[:upper:]' '[:lower:]')
    line=""
    if [[ -f "$settings" ]]; then line=$(awk -v k="$key" '{ i = index($0, ":") } i > 0 && tolower(substr($0, 1, i - 1)) == k { print; exit }' "$settings"); fi
    [[ -n "$line" ]] || { echo "tick.sh: $key is not set in $settings" >&2; exit 1; }
    rest=${line#*: }
    echo "${rest%% — [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9] \"*}" ;;
  list)
    if [[ -f "$settings" ]]; then cat "$settings"; fi ;;
  queue | device-queue)
    case "$sub" in
      list) if [[ -f "$qfile" ]]; then cat "$qfile"; fi ;;
      add)
        touch "$qfile"
        if grep -Fxq -- "$item" "$qfile"; then echo "already queued: $item"; exit 0; fi
        { cat "$qfile"; printf '%s\n' "$item"; } | atomic_put "$qfile"
        echo "queued: $item" ;;
      done)
        if [[ ! -f "$qfile" ]]; then echo "tick.sh: not in $qfile: $item" >&2; exit 1; fi
        if ! grep -Fxq -- "$item" "$qfile"; then echo "tick.sh: not in $qfile: $item" >&2; exit 1; fi
        { grep -Fxv -- "$item" "$qfile" || true; } | atomic_put "$qfile"
        echo "done: $item" ;;
    esac ;;
  lint)
    if [[ ! -f "$tick" ]]; then echo "warn: $tick is missing (tick.sh init)"; exit 1; fi
    warns=0
    n=$(awk 'END { print NR }' "$tick")
    if ((n > 60)); then echo "warn: tick.md has $n lines (keep it at most 60: steps only)"; warns=1; fi
    while IFS= read -r l; do
      echo "warn: tick.md:$l: dated line (history belongs in tick.log)"; warns=1
    done < <(grep -nE '[0-9]{4}-[0-9]{2}-[0-9]{2}' "$tick" | cut -d: -f1 || true)
    while IFS= read -r l; do
      echo "warn: tick.md:$l: names a setting (belongs in owner-settings.md, replaced in place)"; warns=1
    done < <(grep -niE '(^|[^[:alnum:]_-])(lanes?|engines?|models?|devices?)[[:space:]]*[:=]|[0-9]+[[:space:]]+lanes?([^[:alnum:]]|$)' "$tick" | cut -d: -f1 || true)
    exit "$warns" ;;
esac
