#!/usr/bin/env bash
# One merge pass over the open PRs (#411): the merge bot's steps 2-3 (roles/merge-bot.md) as one
# script, so a campaign's merge loop is `merge-pass.sh` plus a sleep instead of its own copy of
# pr-ready.sh and pr-merge.sh logic.
#
# Usage: merge-pass.sh [--repo OWNER/REPO] [--author LOGIN]... [--ignore-check NAME]...
#                      [--exclude-label LABEL]... [--cap N] [--max-untested N --workflow NAME]
#                      [--every SECONDS] [--loop-pid PID] [--advisory-file] [--cancel-every N]
#                      [--main-sync DIR] [--dry-run]
#   --cap           merge at most N PRs this pass (default 8)
#   --max-untested  report the commits on the default branch past the newest one whose --workflow
#                   push run finished green, with a line once N or more; it never caps or holds
#                   merging (forward-fix.md, #660)
#   --every         the loop's sleep, recorded with the heartbeat (loops.sh heartbeat merge-pass)
#   --loop-pid      the loop's PID for the heartbeat (default the parent process: the loop that
#                   runs this pass), so loops.sh status sees the loop alive between passes
#   --advisory-file pass --advisory-file to pr-ready.sh and pr-merge.sh (<state dir>/advisory-checks)
#   --cancel-every  after every N merges, cancel-stale-runs.sh --apply (default 0: never; #413)
#   --main-sync     the owner's main checkout (default $ORCHESTRATE_MAIN_SYNC; off when neither is set):
#                   after each merge, main-sync.sh --repo-dir DIR fast-forwards it (#446). Best effort: its
#                   one-line result goes to stderr as `main-sync: ...`, it is stopped after
#                   ORCHESTRATE_MAIN_SYNC_TIMEOUT seconds (default 120), and a failure never fails the pass.
#   --dry-run       print what it would merge; merge nothing
# A pass:
#   1. main-health.sh (with --workflow when given); red or unknown is reported as one
#      `main <main-health line>` line and never holds the pass (forward-fix.md: one worklane fixes main forward while
#      every PR whose own checks are green keeps merging).
#   2. hold.sh check --release (met holds are released: hold.sh's `released: PR N ...` lines), then
#      supersede-label.sh pass (#556): one `supersede-check.sh --open` read; each duplicate open PR
#      (and both sides of a CONFLICT) is labelled superseded-candidate and held out of pr-ready.sh
#      with --hold, and its `superseded-candidate: ...` / `superseded-conflict: ...` line, any
#      `released <n> ...` line and any `warn: ...` line are printed as they come. Its read failing
#      prints one `warn supersede unknown: ...` line naming the failure and goes on, as GraphQL
#      refused does (`note supersede unknown: ...`): only the PRs already labelled are held (by the
#      label). Any other failure of the step holds the pass (`hold supersede ...`, exit 3). Nothing
#      is closed. Then pr-ready.sh
#      with --author, --ignore-check and --exclude-label (needs-device-recheck and
#      superseded-candidate always), the
#      priority file's PRs and every approved PR (review-ledger.sh shipped) in PR_READY_EXTRA; a short page is reported (`note pr-ready ...`), and
#      shipped-blocked.sh prints each approved PR that is not READY.
#   Serial groups: <state dir>/serial-groups, `NAME REGEX` per line; PRs whose title matches REGEX
#      (extended, any case) merge one per pass (`hold <n> serial:NAME (one merge per pass)`).
#      A PR whose only red check is the approval gate (APPROVAL_CHECK in <state dir>/approval-refresh.env,
#      see approval-refresh.sh) is listed as a `refresh` row, not left as blocked; with no APPROVAL_CHECK
#      nothing changes. The orchestrator runs approval-refresh.sh --pr N for each.
#   3. READY rows in order: the PR numbers in <state dir>/merge-priority first (one per line, in
#      file order), then the rest oldest first. Before each: device-recheck.sh check (anything
#      but exit 0 holds it).
#      Then pr-merge.sh --pr N --head H. After a merge the rows are read again (mergeability of
#      the others changes); `outage:` from pr-merge.sh ends the pass.
# Output, one line each: `merged <n>` | `hold <n> <reason>` | `would merge <n>` (--dry-run)
#   | `refresh <n> <head> only red check: <name> (approval-refresh.sh ...)`
#   | `main <main-health line>` (main red or unknown: reported, the pass goes on)
#   | `untested=<k|unknown> since=<sha> ...` (--max-untested: reported, the pass goes on) | `stop outage <line>`,
#   then `pass merged=<n> held=<n> ready=<n> cap=<n> untested=<k|->`.
# Env: ORCHESTRATE_SCRIPTS_DIR (tests stub the scripts it runs).
# Exit: 0 the pass ran (even with nothing to merge) | 2 usage (also an invalid serial-groups REGEX)
#       | 3 pr-ready.sh failed, the titles serial-groups needs could not be read, or
#         supersede-label.sh failed other than its read (exit 3) or GraphQL refused (exit 4)
#       | 5 Pull Requests outage (4 is no longer used: nothing holds the pass)
set -euo pipefail
# This script's directory with no subshell or dirname process: every script start pays for it (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"
orch_gh_priority high

repo="" cap=8 untested_max="" workflow="" every="" dry=no loop_pid=$PPID advisory=no cancel_every=0 main_sync=${ORCHESTRATE_MAIN_SYNC:-}
authors=() ignores=() excludes=(needs-device-recheck superseded-candidate)
while (($#)); do
  case "$1" in
    --repo) repo=${2:-}; shift $(($# > 1 ? 2 : 1)) ;;
    --author) authors+=("${2:-}"); shift $(($# > 1 ? 2 : 1)) ;;
    --ignore-check) ignores+=("${2:-}"); shift $(($# > 1 ? 2 : 1)) ;;
    --exclude-label) excludes+=("${2:-}"); shift $(($# > 1 ? 2 : 1)) ;;
    --cap) cap=${2:-}; shift $(($# > 1 ? 2 : 1)) ;;
    --max-untested) untested_max=${2:-}; shift $(($# > 1 ? 2 : 1)) ;;
    --workflow) workflow=${2:-}; shift $(($# > 1 ? 2 : 1)) ;;
    --every) every=${2:-}; shift $(($# > 1 ? 2 : 1)) ;;
    --loop-pid) loop_pid=${2:-}; shift $(($# > 1 ? 2 : 1)) ;;
    --advisory-file) advisory=yes; shift ;;
    --cancel-every) cancel_every=${2:-}; shift $(($# > 1 ? 2 : 1)) ;;
    --main-sync) main_sync=${2:-}; shift $(($# > 1 ? 2 : 1)) ;;
    --dry-run) dry=yes; shift ;;
    -h | --help) orch_usage; exit 0 ;;
    *) echo "merge-pass.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done
[[ "$cap" =~ ^(0|[1-9][0-9]*)$ ]] || { echo "merge-pass.sh: --cap needs a number" >&2; exit 2; }
[[ -z "$untested_max" || "$untested_max" =~ ^[0-9]+$ ]] || { echo "merge-pass.sh: --max-untested needs a number" >&2; exit 2; }
[[ -z "$untested_max" || -n "$workflow" ]] || { echo "merge-pass.sh: --max-untested needs --workflow" >&2; exit 2; }
[[ -z "$every" || "$every" =~ ^[0-9]+$ ]] || { echo "merge-pass.sh: --every needs seconds" >&2; exit 2; }
[[ "$loop_pid" =~ ^[0-9]+$ ]] || { echo "merge-pass.sh: --loop-pid needs a PID" >&2; exit 2; }
[[ "$cancel_every" =~ ^(0|[1-9][0-9]*)$ ]] || { echo "merge-pass.sh: --cancel-every needs a number" >&2; exit 2; }
repo=$(orch_repo "$repo")
state=$(orch_state_dir "$repo")

beat() {
  # The loop's PID, not this pass's: the pass exits after each run, the loop lives on.
  local a=(heartbeat merge-pass --repo "$repo" --pid "$loop_pid")
  [[ -z "$every" ]] || a+=(--every "$every")
  orch_run loops.sh "${a[@]}" >/dev/null 2>&1 || true
}
merged=0 held=0 ready=0 untested=-
summary() { echo "pass merged=$merged held=$held ready=$ready cap=$cap untested=$untested"; }

# 1. Main's state, reported only: a red or unknown main never holds merging (forward-fix.md).
mh_args=(--repo "$repo"); [[ -z "$workflow" ]] || mh_args+=(--workflow "$workflow")
mrc=0; mline=$(orch_run main-health.sh "${mh_args[@]}" 2>/dev/null | tail -1) || mrc=$?
((mrc == 0)) || echo "main ${mline:-unknown (main-health.sh exit $mrc)}"

# Untested commits on the default branch past the newest green run of --workflow: reported only.
# It never caps or holds merging (forward-fix.md: merging to main never stops; #660).
if [[ -n "$untested_max" ]]; then
  default=$(orch_default_branch "$repo" 2>/dev/null) || default=""
  green=""
  [[ -z "$default" ]] || green=$("$here/gh-read.sh" --tries 3 -- api "repos/$repo/actions/runs?branch=$default&event=push&status=success&per_page=100" 2>/dev/null |
    jq -r --arg w "$workflow" '[.workflow_runs[]? | select(.name == $w)] | sort_by(.created_at) | last | .head_sha // empty' 2>/dev/null) || green=""
  if [[ -z "$default" ]]; then echo "untested=unknown since=- (the default branch could not be read)"
  elif [[ -z "$green" ]]; then echo "untested=unknown since=- (no green $workflow run on $default)"
  else
    untested=$("$here/gh-read.sh" --tries 3 -- api "repos/$repo/compare/$green...$default" --jq .ahead_by 2>/dev/null) || untested=""
    if [[ "$untested" =~ ^[0-9]+$ ]]; then
      ((untested < untested_max)) || echo "untested=$untested since=${green:0:9} (at or past --max-untested $untested_max; merging continues)"
    else echo "untested=unknown since=${green:0:9}"; untested=-; fi
  fi
fi

# 2-3. READY rows, priority first, then oldest first.
ready_args=(--repo "$repo")
for a in ${authors[@]+"${authors[@]}"}; do ready_args+=(--author "$a"); done
for c in ${ignores[@]+"${ignores[@]}"}; do ready_args+=(--ignore-check "$c"); done
for l in "${excludes[@]}"; do ready_args+=(--exclude-label "$l"); done
merge_args=(--repo "$repo")
for a in ${authors[@]+"${authors[@]}"}; do merge_args+=(--author "$a"); done
for c in ${ignores[@]+"${ignores[@]}"}; do merge_args+=(--ignore-check "$c"); done
if [[ "$advisory" == yes ]]; then ready_args+=(--advisory-file); merge_args+=(--advisory-file); fi

# Holds whose release condition is met are released first (merge-bot step 2).
# hold.sh prints `released: PR N ...` only once the hold file is rewritten.
orch_run hold.sh check --repo "$repo" --release 2>/dev/null | grep -E '^released: PR [0-9]+' || true
# Duplicate open PRs (#556): labelled and held out of this pass; the owner closes one, never this.
sl_args=(pass --repo "$repo"); [[ "$dry" == no ]] || sl_args+=(--dry-run)
src=0; sl=$(orch_run supersede-label.sh "${sl_args[@]}" 2>/dev/null) || src=$?
if ((src != 0 && src != 10 && src != 4 && src != 3)); then echo "hold supersede ${sl:-unknown: supersede-label.sh exit $src}" | head -n 1; beat; summary; exit 3; fi
# A failed read (3) is a warning, GraphQL refused (4) a note: the label alone holds the PRs labelled.
sev=note; ((src != 3)) || sev=warn
while IFS=' ' read -r w n; do
  case "$w" in
    exclude) ready_args+=(--hold "$n") ;;
    unknown:) echo "$sev supersede $w $n" ;;
    *) [[ -z "$w" ]] || echo "$w $n" ;;
  esac
done <<<"$sl"
# Priority PRs are classified even when a full page leaves them out (PR_READY_EXTRA).
extra=$(awk '/^[0-9]+/ { sub(/[^0-9].*/, ""); printf "%s ", $0 }' "$state/merge-priority" 2>/dev/null || true)
# So are approved PRs that are still open (a ship verdict in the review ledger, #414): a short
# page never hides them. The ledger keeps merged ones too, so only open PRs count; when the open
# list cannot be read, none are added.
shipped=$(orch_run review-ledger.sh shipped --repo "$repo" 2>/dev/null | awk '{ print $1 }' || true)
if [[ -n "$shipped" ]] && open=$("$here/gh-read.sh" --tries 3 -- api --paginate "repos/$repo/pulls?state=open&per_page=100" --jq '.[].number' 2>/dev/null); then
  extra+=$(awk 'NR == FNR { o[$1] = 1; next } ($1 in o) { printf "%s ", $1 }' <(printf '%s\n' "$open") <(printf '%s\n' "$shipped") || true)
fi
# rows: "<n> <head>" for every READY row, in merge order. The full rows are kept in $rowfile for
# shipped-blocked.sh, and pr-ready's summary line in $sumfile.
rowfile=$(mktemp "${TMPDIR:-/tmp}/merge-pass-rows.XXXXXX") sumfile=$(mktemp "${TMPDIR:-/tmp}/merge-pass-sum.XXXXXX")
trap 'rm -f "$rowfile" "$sumfile"' EXIT
rows() {
  PR_READY_EXTRA="${PR_READY_EXTRA:-} $extra" orch_run pr-ready.sh "${ready_args[@]}" >"$rowfile" 2>"$sumfile" || return 1
  awk -F'\t' '$2 == "READY" { print $1, $3 }' "$rowfile" |
    awk -v pf="$state/merge-priority" 'BEGIN { while ((getline l < pf) > 0) if (l ~ /^[0-9]+/) { sub(/[^0-9].*/, "", l); if (!(l in rank)) rank[l] = ++r } }
      { k = ($1 in rank) ? rank[$1] : 1000000 + $1; print k, $0 }' | sort -n | cut -d' ' -f2-
}
# Serial groups (#412): <state dir>/serial-groups, one `NAME REGEX` per line (# comments): open
# PRs whose title matches REGEX (extended, any case) merge one per pass, so PRs that edit the same
# files land one at a time on a fresh base. The first READY row of a group in merge order goes;
# when it merges, every group it is in waits for the next pass. Titles are read over REST (every
# page; works where GraphQL is refused); a READY PR missing from that list is read on its own, and
# held (`serial:unknown`) when that fails. An invalid REGEX, or a NAME that is not letters,
# digits, . _ -, is a usage error (exit 2).
groups_of() { :; }
gfile="$state/serial-groups"
if [[ -f "$gfile" ]]; then
  groups=$(sed -e 's/\r$//' -e 's/^[[:space:]]*//' "$gfile" | grep -v -e '^$' -e '^#' || true)
  while read -r name re; do
    [[ -n "$name" ]] || continue
    # Names are words (they are split and matched unquoted below).
    [[ "$name" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "merge-pass.sh: serial-groups: group name $name: use letters, digits, . _ -" >&2; exit 2; }
    grc=0; grep -qE -- "${re:-}" </dev/null 2>/dev/null || grc=$?
    if [[ -z "$re" ]] || ((grc == 2)); then echo "merge-pass.sh: serial-groups: no valid REGEX for group $name" >&2; exit 2; fi
  done <<<"$groups"
  titles=$("$here/gh-read.sh" --tries 3 -- api --paginate "repos/$repo/pulls?state=open&per_page=100" \
    --jq '.[] | "\(.number)\t\(.title)"' 2>/dev/null) ||
    { echo "merge-pass.sh: serial-groups is set but the PR titles could not be read; nothing merged" >&2; beat; summary; exit 3; }
  # groups_of N: every group whose regex matches N's title (one per line); `?` when the title
  # cannot be read.
  groups_of() {
    local t name re
    t=$(awk -F'\t' -v n="$1" '$1 == n { sub(/^[^\t]*\t/, ""); print; exit }' <<<"$titles")
    if [[ -z "$t" ]]; then
      t=$("$here/gh-read.sh" --tries 3 -- api "repos/$repo/pulls/$1" --jq .title 2>/dev/null) || { echo "?"; return 0; }
      titles+=$'\n'"$1"$'\t'"$t"
    fi
    while read -r name re; do
      [[ -n "$re" ]] || continue
      ! grep -qiE -- "$re" <<<"$t" || echo "$name"
    done <<<"$groups"
  }
fi
merged_groups=" "
done_prs=" "
if ! list=$(rows); then echo "merge-pass.sh: pr-ready.sh failed; nothing merged" >&2; beat; summary; exit 3; fi
ready=$(grep -c . <<<"$list" || true)
# Older PRs may be missing from a short page: say so every pass.
sum=$(tail -n 1 "$sumfile")
case "$sum" in *truncated=yes* | *page=*) echo "note pr-ready $sum" ;; esac
# A BLOCK row whose only red check is the approval gate (APPROVAL_CHECK in <state dir>/approval-refresh.env,
# #441) is a `refresh` row, not blocked: approval-refresh.sh --pr N clears it. No config, no rows.
refresh=$(orch_conf_get "$state/approval-refresh.env" APPROVAL_CHECK)
refresh_rows=""
if [[ -n "$refresh" ]]; then
  # The detail is space-separated reasons, and a check name may hold spaces, so `fail:<names>` runs
  # up to the next known reason token; the whole run must equal the one APPROVAL_CHECK name.
  refresh_rows=$(awk -F'\t' -v c="$refresh" '
    $2 == "BLOCK" && match($6, /(^| )fail:/) {
      before = substr($6, 1, RSTART - 1); rest = substr($6, RSTART + RLENGTH)
      after = ""
      if (match(rest, / (conflict|missing-required:|few-checks=|pending:|mergeable=|threads=|policy=unknown|checks=unknown|behind)/)) {
        after = substr(rest, RSTART); rest = substr(rest, 1, RSTART - 1)
      }
      other = before " " after; gsub(/^ +| +$/, "", other); gsub(/  +/, " ", other)
      if (rest == c && (other == "" || other == "behind")) print $1, $3
    }' "$rowfile")
  while read -r n h; do
    [[ -z "$n" ]] || echo "refresh $n $h only red check: $refresh (approval-refresh.sh --repo $repo --pr $n)"
  done <<<"$refresh_rows"
fi
# Approved PRs that are not READY: a refresh row already says why, so it is not repeated as blocked.
orch_run shipped-blocked.sh --repo "$repo" --rows "$rowfile" 2>/dev/null |
  RR="$refresh_rows" awk 'BEGIN { n = split(ENVIRON["RR"], l, "\n"); for (i = 1; i <= n; i++) { split(l[i], f, " "); if (f[1] != "") skip["#" f[1]] = 1 } } !($2 in skip)' || true
while ((merged < cap)); do
  next="" head=""
  while read -r n h; do
    [[ -n "$n" && "$done_prs" != *" $n "* ]] || continue
    next=$n head=$h; break
  done <<<"$list"
  [[ -n "$next" ]] || break
  done_prs+="$next "
  gs=$(groups_of "$next" | tr '\n' ' ')
  if [[ "$gs" == "? " ]]; then echo "hold $next serial:unknown (its title could not be read)"; held=$((held + 1)); continue; fi
  busy=""
  for g in $gs; do [[ "$merged_groups" != *" $g "* ]] || { busy=$g; break; }; done
  if [[ -n "$busy" ]]; then echo "hold $next serial:$busy (one merge per pass)"; held=$((held + 1)); continue; fi
  dl=$(orch_run device-recheck.sh check --repo "$repo" --pr "$next" 2>/dev/null) && drc=0 || drc=$?
  # Anything but a clear answer holds: a crash must not let a device-regression fix through.
  if ((drc != 0)); then echo "hold $next ${dl:-device-recheck.sh exit $drc}"; held=$((held + 1)); continue; fi
  if [[ "$dry" == yes ]]; then echo "would merge $next"; merged=$((merged + 1)); merged_groups+="$gs"; continue; fi
  out=$(orch_run pr-merge.sh "${merge_args[@]}" --pr "$next" --head "$head" 2>&1) && rc=0 || rc=$?
  first=$(head -n 1 <<<"$out")
  if ((rc == 0)); then
    echo "merged $next"; merged=$((merged + 1)); merged_groups+="$gs"
    # The owner's main checkout follows the default branch (#446): best effort, never fails the pass.
    if [[ -n "$main_sync" ]]; then
      # Bounded (ORCHESTRATE_MAIN_SYNC_TIMEOUT, default 120 s): a hung fetch must not hold the pass.
      ms_rc=0
      ms_out=$(orch_timeout "${ORCHESTRATE_MAIN_SYNC_TIMEOUT:-120}" "$(orch_script_path main-sync.sh)" --repo-dir "$main_sync" 2>&1 </dev/null) || ms_rc=$?
      if ((ms_rc == 124)); then echo "main-sync: timed out after ${ORCHESTRATE_MAIN_SYNC_TIMEOUT:-120}s; main checkout not synced" >&2
      elif [[ -n "$ms_out" ]]; then head -n 3 <<<"$ms_out" >&2; fi
    fi
    # Stale runs hold runners current heads wait for (#413): cancel them every N merges.
    if ((cancel_every > 0 && merged % cancel_every == 0)); then
      orch_run cancel-stale-runs.sh --repo "$repo" --apply 2>/dev/null | tail -n 1 | sed 's/^/cancel-stale-runs /' || true
    fi
    list=$(rows) || { echo "merge-pass.sh: pr-ready.sh failed after a merge; pass ended" >&2; break; }
    continue
  fi
  echo "hold $next exit=$rc ${first:-}"; held=$((held + 1))
  if ((rc == 10)) && [[ "$out" == *outage:* ]]; then echo "stop outage $first"; beat; summary; exit 5; fi
done
beat
summary
