#!/usr/bin/env bash
# PR shepherd (#454): one pass over the open PRs of every engine (local lanes, Hive workers, cloud
# routines) that says, one line per PR, what the PR needs next, so a campaign reviews, holds,
# repairs and merges in one pass instead of hand-written merge, watch and review loops kept in
# scratchpads. The role that runs it, and does the review and repair steps, is roles/pr-shepherd.md.
#
# Usage: shepherd.sh pass      [--repo OWNER/REPO] [--author LOGIN]... [--dry-run]
#        shepherd.sh reviewing --pr N --head SHA [--repo OWNER/REPO]
#        shepherd.sh engine    --pr N --engine local|hive|cloud [--repo OWNER/REPO]
#        shepherd.sh followed  --pr N --issue M [--repo OWNER/REPO]
#   pass       read the open PRs (gh-read.sh, REST), their readiness (pr-ready.sh with --author; a row
#              whose mergeable state is UNKNOWN, as it reads for a few seconds after a merge, is read
#              again once after ORCHESTRATE_SHEPHERD_UNKNOWN_SLEEP seconds, default 5), the review
#              ledger (review-ledger.sh list and inflight) and this script's own rows, then print
#              one action line per PR, in PR order (TSV: action  pr  head  detail):
#                review     no review verdict covers the head: start one (detail `batch:<k>`)
#                re-review  the head moved past the reviewed head R (a fix or repair pushed, the
#                           author pushed after a verdict, or a ship went stale), or a repair
#                           ended: review the delta from R (detail `from:<R> batch:<k>`)
#                hold       fix-first or rethink on a PR whose engine merges on green and that is
#                           not a draft: mark it draft so it cannot merge during the repair
#                repair     fix-first on a held PR: route the repair to its engine (`engine:<e>`)
#                ready      ship covers the head of a PR this script marked draft: mark it ready
#                merge      ship covers the head and pr-ready.sh says READY
#                follow-up  the PR merged while its latest verdict was fix-first or rethink: file
#                           the findings as follow-up issues, then `shepherd.sh followed`
#                wait       nothing to do yet: `review since:<iso>`, `fixing`, `repair session:<id>`,
#                           `repair-queued behind:#<m>`, `checks <detail>`, or `merged-mid-review`
#                           (a PR that merged while its review ran: its findings become follow-ups)
#                skip       another role or the owner owns it: `draft` (the author's own), `rethink`
#                           (the owner decides), or pr-ready.sh's verdict and detail (BLOCK, BEHIND,
#                           SKIP hold or label), for the rebase bot or PR doctor
#              Batches: review and re-review lines are numbered into batches of
#              ORCHESTRATE_SHEPHERD_BATCH (default 4) PRs, one Opus reviewer per batch.
#              One repair at a time: at most ORCHESTRATE_SHEPHERD_REPAIRS (default 1) repairs run at
#              once (ledger `fixing` or `repairing` latest rows on open PRs); later fix-first PRs wait.
#              Engine: the latest `shepherd.sh engine` row for the PR, else `cloud` for a head branch
#              named work/<n>-auto (the cloud briefs' branch), else `local`. Engines that merge their
#              own PRs on green: ORCHESTRATE_SHEPHERD_SELF_MERGE (default "hive"; space separated).
#              A review started (`shepherd.sh reviewing`) more than ORCHESTRATE_SHEPHERD_REVIEW_HOURS
#              (default 3) ago with no verdict since counts as lost: the PR is listed for review again.
#              Merged PRs: every PR not open whose latest verdict (fix-first or rethink, within
#              ORCHESTRATE_SHEPHERD_FOLLOWUP_DAYS, default 14, and not yet `followed`) or review in
#              flight is the shepherd's is read (pulls/<n>); merged ones print follow-up or wait,
#              closed ones nothing, an unreadable one `unknown <pr> - state unreadable`.
#              Last line: `shepherd prs=<n> review=<n> re-review=<n> hold=<n> repair=<n> ready=<n>
#              merge=<n> follow-up=<n> wait=<n> skip=<n>`.
#              Without --dry-run it also runs `review-ledger.sh settle` first (ends finished cloud
#              repairs), applies each hold (`gh pr ready N --undo`) and ready (`gh pr ready N`) and
#              records it, then, when any PR is merge, runs merge-pass.sh (same --repo and --author),
#              one merge at a time, each of its lines prefixed `merge-pass `. Review, re-review,
#              repair and follow-up are the role's (roles/pr-shepherd.md): this script never reviews,
#              routes a repair or files an issue. With --dry-run it writes nothing at all.
#   reviewing  record that a review of HEAD started (so the next pass waits for it).
#   engine     record which engine owns the PR.
#   followed   record that the merged PR's findings were filed as follow-up issue M.
# State: <state dir>/shepherd.tsv, one row per event: iso  pr  event  head  note (event reviewing,
# engine, draft-hold, ready, followed; `-` for an empty head or note). Only appended.
# Env: ORCHESTRATE_SCRIPTS_DIR (tests stub the scripts it runs), ORCHESTRATE_NOW (clock).
# Exit: 0 ok | 2 usage | 3 the open PRs or pr-ready.sh could not be read | 4 the ledger could not
#       be read | 5 a write failed (a draft or ready mark, or a state row; the pass still prints
#       every line)
set -euo pipefail
# This script's directory with no subshell or dirname process: every script start pays for it (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"
orch_gh_priority normal

usage() { orch_usage >&2; exit 2; }
bad() { echo "shepherd.sh: $*" >&2; exit 2; }
cmd=${1:-}
case "$cmd" in
  pass | reviewing | engine | followed) shift ;;
  -h | --help) orch_usage; exit 0 ;;
  *) usage ;;
esac
repo="" pr="" head="" engine="" issue="" dry=no
authors=()
while (($#)); do
  case "$1" in
    --repo) repo=${2:-}; shift 2 || usage ;;
    --author) authors+=("${2:-}"); shift 2 || usage ;;
    --pr) pr=${2#\#}; shift 2 || usage ;;
    --head) head=${2:-}; shift 2 || usage ;;
    --engine) engine=${2:-}; shift 2 || usage ;;
    --issue) issue=${2#\#}; shift 2 || usage ;;
    --dry-run) dry=yes; shift ;;
    -h | --help) orch_usage; exit 0 ;;
    *) echo "shepherd.sh: unknown argument: $1" >&2; usage ;;
  esac
done
case "$cmd" in
  pass) [[ -z "$pr$head$engine$issue" ]] || bad "pass takes no --pr, --head, --engine or --issue" ;;
  reviewing) [[ "$pr" =~ ^[0-9]+$ && "$head" =~ ^[0-9a-f]{7,40}$ ]] || bad "reviewing needs --pr N --head SHA" ;;
  engine) [[ "$pr" =~ ^[0-9]+$ && "$engine" =~ ^(local|hive|cloud)$ ]] || bad "engine needs --pr N --engine local|hive|cloud" ;;
  followed) [[ "$pr" =~ ^[0-9]+$ && "$issue" =~ ^[0-9]+$ ]] || bad "followed needs --pr N --issue M" ;;
esac
[[ "$cmd" == pass || ${#authors[@]} -eq 0 ]] || bad "--author is for pass"
[[ "$cmd" == pass || "$dry" == no ]] || bad "--dry-run is for pass"

repo=$(orch_repo "$repo")
state=$(orch_state_dir "$repo")
file="$state/shepherd.tsv"
now=$(orch_now)
iso=$(orch_iso "$now")

# put PR EVENT HEAD NOTE: append one state row.
put() { mkdir -p "$state" && printf '%s\t%s\t%s\t%s\t%s\n' "$iso" "$1" "$2" "${3:--}" "${4:--}" >>"$file"; }

case "$cmd" in
  reviewing) put "$pr" reviewing "$head" -; exit 0 ;;
  engine) put "$pr" engine - "$engine"; exit 0 ;;
  followed) put "$pr" followed - "$issue"; exit 0 ;;
esac

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# --- reads -------------------------------------------------------------------------------------
[[ "$dry" == yes ]] || orch_run review-ledger.sh settle --repo "$repo" >/dev/null 2>&1 || true

# Open PRs: number  login  head ref  draft  head sha.
if ! "$here/gh-read.sh" --tries 3 -- api --paginate "repos/$repo/pulls?state=open&per_page=100" \
  --jq '.[] | [.number, .user.login, .head.ref, .draft, .head.sha] | @tsv' >"$tmp/open" 2>"$tmp/err"; then
  echo "shepherd.sh: the open PRs could not be read: $(tail -n 1 "$tmp/err")" >&2
  exit 3
fi

ready_args=(--repo "$repo")
for a in ${authors[@]+"${authors[@]}"}; do ready_args+=(--author "$a"); done
if ! orch_run pr-ready.sh "${ready_args[@]}" >"$tmp/rows" 2>"$tmp/err"; then
  echo "shepherd.sh: pr-ready.sh failed: $(tail -n 1 "$tmp/err")" >&2
  exit 3
fi
# After a merge GitHub reads mergeable UNKNOWN for a few seconds: read such a row once more.
if grep -qiE $'\t(UNKNOWN)\t|mergeable=unknown' "$tmp/rows"; then
  sleep "${ORCHESTRATE_SHEPHERD_UNKNOWN_SLEEP:-5}"
  : >"$tmp/rows2"
  tab=$'\t'
  while IFS= read -r row; do
    n=${row%%$'\t'*}
    if [[ "$row" == *"$tab"UNKNOWN"$tab"* || "$row" == *[Mm]ergeable=[Uu][Nn][Kk][Nn][Oo][Ww][Nn]* ]] &&
      fresh=$(orch_run pr-ready.sh "${ready_args[@]}" --pr "$n" 2>/dev/null | awk -F'\t' -v n="$n" '$1 == n' | tail -n 1) &&
      [[ -n "$fresh" ]]; then
      row=$fresh
    fi
    printf '%s\n' "$row" >>"$tmp/rows2"
  done <"$tmp/rows"
  mv "$tmp/rows2" "$tmp/rows"
fi

if ! orch_run review-ledger.sh list --repo "$repo" >"$tmp/ledger" 2>"$tmp/err" ||
  ! orch_run review-ledger.sh inflight --repo "$repo" >"$tmp/inflight" 2>>"$tmp/err"; then
  echo "shepherd.sh: the review ledger could not be read: $(tail -n 1 "$tmp/err")" >&2
  exit 4
fi
[[ -f "$file" ]] && cp "$file" "$tmp/own" || : >"$tmp/own"

# --- per-PR facts ------------------------------------------------------------------------------
# ledger_latest PR -> "verdict<TAB>head<TAB>iso" of the PR's newest ledger row (empty: none).
ledger_latest() { awk -F'\t' -v p="$1" '$2 == p { l = $3 "\t" $4 "\t" $1 } END { if (l != "") print l }' "$tmp/ledger"; }
# reviewed PR -> the head of the PR's newest review verdict recorded with a head (`-`: none). A
# fix-first whose note starts `red:` is pr-merge.sh --route-red's (#666): red CI, not a review.
reviewed() { awk -F'\t' -v p="$1" '$2 == p && $3 ~ /^(ship|fix-first|rethink|incomplete)$/ && $4 != "-" && !($3 == "fix-first" && index($5, "red:") == 1) { h = $4 } END { print (h == "" ? "-" : h) }' "$tmp/ledger"; }
# own_last PR EVENT... -> "event<TAB>head<TAB>note<TAB>iso" of the PR's newest own row of those events.
own_last() {
  local p=$1; shift
  awk -F'\t' -v p="$p" -v ev=" $* " '$2 == p && index(ev, " " $3 " ") { l = $3 "\t" $4 "\t" $5 "\t" $1 } END { if (l != "") print l }' "$tmp/own"
}
# review_running PR HEAD -> the start time when a review of HEAD started (not lost) with no review
# verdict for HEAD recorded since; else nothing.
cutoff_review=$(orch_iso $((now - ${ORCHESTRATE_SHEPHERD_REVIEW_HOURS:-3} * 3600)))
review_running() {
  local r t
  r=$(awk -F'\t' -v p="$1" -v h="$2" '$2 == p && $3 == "reviewing" && $4 == h { t = $1 } END { print t }' "$tmp/own")
  [[ -n "$r" && ! "$r" < "$cutoff_review" ]] || return 0
  t=$(awk -F'\t' -v p="$1" -v h="$2" -v t="$r" '$2 == p && $4 == h && $3 ~ /^(ship|fix-first|rethink|incomplete)$/ && !($3 == "fix-first" && index($5, "red:") == 1) && $1 >= t { f = 1 } END { print f + 0 }' "$tmp/ledger")
  [[ "$t" == 1 ]] || echo "$r"
}
self_merge=" ${ORCHESTRATE_SHEPHERD_SELF_MERGE:-hive} "
engine_of() {
  local e ref
  e=$(own_last "$1" engine | cut -f3)
  if [[ -z "$e" ]]; then
    ref=$(awk -F'\t' -v p="$1" '$1 == p { print $3 }' "$tmp/open")
    if [[ "$ref" =~ ^work/[0-9]+-auto$ ]]; then e=cloud; else e=local; fi
  fi
  echo "$e"
}

# Repairs running now: open PRs whose latest ledger row is fixing or repairing.
repairing_prs=()
while IFS=$'\t' read -r n _; do
  [[ -n "$n" ]] || continue
  v=$(ledger_latest "$n" | cut -f1)
  [[ "$v" != fixing && "$v" != repairing ]] || repairing_prs+=("$n")
done <"$tmp/open"
repair_cap=${ORCHESTRATE_SHEPHERD_REPAIRS:-1}
repairs_running=${#repairing_prs[@]}

batch_size=${ORCHESTRATE_SHEPHERD_BATCH:-4}
in_batch=0 batch=1
# next_batch: count one more PR into the current batch (a new batch once it is full); no subshell,
# so the count carries from PR to PR.
next_batch() {
  if ((in_batch >= batch_size)); then batch=$((batch + 1)) in_batch=0; fi
  in_batch=$((in_batch + 1))
}

: >"$tmp/out"
emit() { printf '%s\t%s\t%s\t%s\n' "$1" "$2" "${3:--}" "${4:--}" >>"$tmp/out"; }

# review_or_wait ACTION DETAIL: the review line for PR $n at head $h, or wait while a review of
# that head is running ($running, from review_running).
review_or_wait() {
  if [[ -n "$running" ]]; then emit wait "$n" "$h" "review since:$running"
  else next_batch; emit "$1" "$n" "$h" "${2:+$2 }batch:$batch"; fi
}

# --- open PRs ----------------------------------------------------------------------------------
sort -t $'\t' -k1,1n "$tmp/rows" >"$tmp/rows.sorted"
while IFS=$'\t' read -r n verdict h _mergeable _passed detail _rest; do
  [[ "$n" =~ ^[0-9]+$ ]] || continue
  odraft=$(awk -F'\t' -v p="$n" '$1 == p { print $4 }' "$tmp/open")
  [[ -n "$h" && "$h" != - ]] || h=$(awk -F'\t' -v p="$n" '$1 == p { print $5 }' "$tmp/open")
  draft=no
  [[ "$odraft" != true && ! ("$verdict" == SKIP && "$detail" == draft*) ]] || draft=yes
  held=no
  [[ "$(own_last "$n" draft-hold ready | cut -f1)" != draft-hold ]] || held=yes
  if [[ "$draft" == yes && "$held" == no ]]; then emit skip "$n" "$h" draft; continue; fi
  if [[ "$verdict" == SKIP && "$detail" == fork* ]]; then emit skip "$n" "$h" fork; continue; fi

  IFS=$'\t' read -r v vh _ < <(ledger_latest "$n") || true
  v=${v:-} vh=${vh:--}
  r=$(reviewed "$n")
  e=$(engine_of "$n")
  running=$(review_running "$n" "$h")
  case "$v" in
    "")
      review_or_wait review "" ;;
    incomplete)
      review_or_wait review "incomplete" ;;
    repairing)
      s=$(awk -F'\t' -v p="$n" '$1 == p { s = $2 } END { print s }' "$tmp/inflight")
      emit wait "$n" "$h" "repair session:${s:--} engine:$e" ;;
    fixing)
      if [[ "$vh" != - && "$vh" != "$h" ]]; then review_or_wait re-review "from:$r"
      else emit wait "$n" "$h" "fixing engine:$e"; fi ;;
    repaired)
      review_or_wait re-review "from:$r" ;;
    fix-first | rethink)
      if [[ "$vh" != - && "$vh" != "$h" ]]; then
        review_or_wait re-review "from:$vh"
      elif [[ "$draft" == no && "$self_merge" == *" $e "* ]]; then
        emit hold "$n" "$h" "draft engine:$e verdict:$v"
      elif [[ "$v" == rethink ]]; then
        emit skip "$n" "$h" "rethink (the owner decides)"
      elif ((repairs_running >= repair_cap)); then
        emit wait "$n" "$h" "repair-queued behind:#${repairing_prs[0]:-?}"
      else
        emit repair "$n" "$h" "engine:$e from:${vh}"
        repairing_prs+=("$n") repairs_running=$((repairs_running + 1))
      fi ;;
    ship)
      if [[ "$draft" == yes ]]; then
        # Our draft hold: pr-ready.sh judges no staleness for a draft, so compare the heads here.
        if [[ "$vh" == "$h" || "$vh" == - ]]; then emit ready "$n" "$h" "engine:$e"
        else review_or_wait re-review "from:$vh"; fi
      elif [[ "$detail" == *review:stale* ]]; then
        review_or_wait re-review "from:$vh"
      else
        case "$verdict" in
          READY) emit merge "$n" "$h" - ;;
          WAIT) emit wait "$n" "$h" "checks $detail" ;;
          *) emit skip "$n" "$h" "$verdict $detail" ;;
        esac
      fi ;;
    *)
      emit skip "$n" "$h" "ledger:$v" ;;
  esac
done <"$tmp/rows.sorted"

# --- merged PRs --------------------------------------------------------------------------------
cutoff_follow=$(orch_iso $((now - ${ORCHESTRATE_SHEPHERD_FOLLOWUP_DAYS:-14} * 86400)))
{
  awk -F'\t' '$2 ~ /^[0-9]+$/ { print $2 }' "$tmp/ledger"
  awk -F'\t' '$3 == "reviewing" { print $2 }' "$tmp/own"
} | sort -un >"$tmp/known"
while IFS= read -r n; do
  awk -F'\t' -v p="$n" '$1 == p { f = 1 } END { exit !f }' "$tmp/open" && continue
  IFS=$'\t' read -r v vh vt < <(ledger_latest "$n") || true
  v=${v:-} vh=${vh:--} vt=${vt:-}
  rr=$(awk -F'\t' -v p="$n" '$2 == p && $3 == "reviewing" { h = $4 } END { print h }' "$tmp/own")
  running=""
  [[ -z "$rr" ]] || running=$(review_running "$n" "$rr")
  followed=$(own_last "$n" followed | cut -f4)
  due=no
  if [[ ("$v" == fix-first || "$v" == rethink) && ! "$vt" < "$cutoff_follow" && ("$followed" == "" || "$followed" < "$vt") ]]; then due=yes; fi
  [[ "$due" == yes || -n "$running" ]] || continue
  if ! st=$("$here/gh-read.sh" --tries 3 -- api "repos/$repo/pulls/$n" --jq '[.state, (.merged_at // "")] | @tsv' 2>/dev/null); then
    emit unknown "$n" - "state unreadable"; continue
  fi
  [[ "$st" == *$'\t'?* ]] || continue # closed without merging, or (oddly) open: nothing to file
  if [[ -n "$running" ]]; then emit wait "$n" "$rr" "merged-mid-review since:$running"
  else emit follow-up "$n" "$vh" "verdict:$v"; fi
done <"$tmp/known"

# --- output, then the writes -------------------------------------------------------------------
cat "$tmp/out"
count() { awk -F'\t' -v a="$1" '$1 == a { n++ } END { print n + 0 }' "$tmp/out"; }
summary="shepherd prs=$(awk 'END { print NR }' "$tmp/out")"
for a in review re-review hold repair ready merge follow-up wait skip; do summary+=" $a=$(count "$a")"; done

rc=0
if [[ "$dry" == no ]]; then
  while IFS=$'\t' read -r a n h _; do
    case "$a" in
      hold) if gh pr ready "$n" --repo "$repo" --undo >/dev/null 2>"$tmp/err" && put "$n" draft-hold "$h" -; then :
            else echo "failed hold $n: $(tail -n 1 "$tmp/err")"; rc=5; fi ;;
      ready) if gh pr ready "$n" --repo "$repo" >/dev/null 2>"$tmp/err" && put "$n" ready "$h" -; then :
             else echo "failed ready $n: $(tail -n 1 "$tmp/err")"; rc=5; fi ;;
    esac
  done <"$tmp/out"
  if [[ "$(count merge)" != 0 ]]; then
    mp_args=(--repo "$repo")
    for a in ${authors[@]+"${authors[@]}"}; do mp_args+=(--author "$a"); done
    orch_run merge-pass.sh "${mp_args[@]}" 2>&1 | sed 's/^/merge-pass /' || true
  fi
fi
echo "$summary"
exit "$rc"
