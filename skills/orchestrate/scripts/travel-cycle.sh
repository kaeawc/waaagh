#!/usr/bin/env bash
# One traveling-mode orchestrator pass for a target repository (traveling-mode.md, "Hourly cycle"):
# what the hourly cloud routine runs while the host is off. It writes no code, never merges or posts
# orchestrate/review with its own identity (the App broker does: app-broker.sh), and works only
# while the store says MODE=traveling and it holds the store's lease.
#
# Usage: travel-cycle.sh run --repo OWNER/REPO --store DIR --holder ID [--app LOGIN]
#                            [--merge-cap N] [--review-cap N] [--repair-cap N] [--busy N]
#                            [--ready-label L] [--stale-hours H] [--route-low N] [--route-cap N]
#                            [--route-hours H] [--route-again-hours H] [--dry-run]
#   --store   a checkout of the state store; its <owner>__<repo>/ folder is the state dir
#   --holder  this run's lease holder id, e.g. cloud-run:<session id>
#   --app     the App's login, whose orchestrate/review statuses count (default ORCHESTRATE_APP_LOGIN,
#             else tinkworks-bot[bot] on a tinkworks repository, else waaagh-bot[bot])
#   caps      merges per pass (8), cloud-review labels per pass (6), cloud-repair labels per pass
#             (4), worker labels live at once before dispatch stops (10)
#   --ready-label  issues a cloud worker may take (default cloud-ready)
#   --stale-hours  a worker label this old with no activity on its item is removed (default 3)
#   --route-low    fewer dispatchable --ready-label issues than this asks for routing (default twice
#                  --busy); --route-cap issues per request (10); --route-hours between requests (6);
#                  --route-again-hours before an issue still unrouted is asked for again (72)
#   --dry-run  read everything, take no lease and write nothing: each write is printed as
#              `would <action> ...` instead
# Steps, each journaled to the store (journal.tsv) unless --dry-run:
#   1 lease     MODE must be traveling and the lease must be free, expired or this holder's
#   2 main      main-health.sh, reported as main=<state>; it never stops merging (forward-fix.md:
#               a red main is one worklane's job while the rest keep merging). Red: file the
#               main-red issue (or comment on the open one) with cloud-triage, once per set of red
#               runs; that issue is the one fix lane's claim
#   3 settle    review-ledger.sh settle; end a repair --stale-hours old whose PR no longer carries
#               cloud-repair (its worker ended without a REPAIR-END comment): the PR stays held until
#               a review says ship; mirror the App's orchestrate/review statuses into the
#               ledger; confirm earlier merge requests that GitHub shows merged; remove worker
#               labels older than --stale-hours with no activity since; remove cloud-dispatched
#               from an issue whose work/<N>-auto PR merged after its latest dispatch (a "Part of
#               #N" PR leaves the issue open, cloud-ready kept), or that has no open PR on that
#               branch or naming #N and is --stale-hours idle
#   4 merge     whether main is green, red or unknown: READY (pr-ready.sh: the PR's own checks
#               green), App status success at the head (newer than any answered thread the row
#               counts: pr-ready.sh answered:<time>), latest ledger verdict ship, no repair in
#               flight, not held: app-broker.sh merge
#   5 review    READY PRs, and PRs otherwise READY but held until review-ship (a repair's hold),
#               with no App status at the head (or none newer than an answered thread) and no
#               cloud-review label: add it
#   6 repair    BLOCK PRs with a failing check or a conflict; PRs SKIP review:stale or
#               review:fix-first, or held until review-ship (never the hold label or an owner's
#               hold), whose judged verdict is BLOCK with a failing check or a conflict; BLOCK PRs
#               whose only blocker is unresolved review threads (no review-ship hold); and PRs whose
#               App orchestrate/review at the head is failure (fix-first); with no cloud-repair
#               label, no repair in flight and none added in the last hour (all but the first kind:
#               none ever at that head): add it and record the repair (review-ledger.sh repair).
#               A Dependabot PR is never labelled: a conflict gets `@dependabot rebase` once per head
#   7 dispatch  open --ready-label issues with no worker label, no open PR closing them and no
#               open blocker (open-blockers.sh): add cloud-dispatch until --busy labels are live
#   7b route    fewer than --route-low dispatchable --ready-label issues left after step 7 (no worker
#               label, no open PR closing them, not found blocked): ask worker-triage to route the
#               oldest --route-cap unrouted open issues (no route label, no skip label, not
#               excluded by the owner: route:parked or a label in <state dir>/route-exclude; opened
#               by the owner or a bot of ours, unassigned, no worker label or hold, no open PR
#               naming it, not asked for in the last --route-again-hours). One open route-request
#               issue carries the batch and cloud-triage, like main-red; no new request within
#               --route-hours of the last. A cloud-triage left on it longer is a failed run: the
#               label is taken off and added again with the next batch (#672)
#   8 hygiene   strip Co-Authored-By and "Generated with" lines from bodies of PRs on work/*-auto
#   9 release   journal the pass and release the lease
# Output: progress lines, then one summary line:
#   pass merged=<n> reviews=<n> repairs=<n> dispatched=<n> main=<green|red|unknown> [skipped=<why>] [store=<what>]
#   store= appears only when the store missed a write: lease-not-released (it stays held until it
#   expires), lease-lost (it expired and another run took it), journal-rows-lost:<n>
# Exit: 0 the pass ran, or was skipped (mode local, lease held) | 3 the store or GitHub could not be
#   read where the pass cannot go on | 2 usage
set -euo pipefail
# This script's directory with no subshell or dirname process: every script start pays for it (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"
orch_gh_priority normal

[[ "${1:-}" == run ]] || { [[ "${1:-}" == -h || "${1:-}" == --help ]] && { orch_usage; exit 0; }; orch_usage >&2; exit 2; }
shift
repo="" store="" holder="" app="" merge_cap=8 review_cap=6 repair_cap=4 busy=10 ready_label=cloud-ready stale_h=3 dry=no
route_low="" route_cap=10 route_h=6 route_again_h=72
while (($#)); do
  case "$1" in
    --repo) repo=${2:-}; shift 2 ;;
    --store) store=${2:-}; shift 2 ;;
    --holder) holder=${2:-}; shift 2 ;;
    --app) app=${2:-}; shift 2 ;;
    --merge-cap) merge_cap=${2:-}; shift 2 ;;
    --review-cap) review_cap=${2:-}; shift 2 ;;
    --repair-cap) repair_cap=${2:-}; shift 2 ;;
    --busy) busy=${2:-}; shift 2 ;;
    --ready-label) ready_label=${2:-}; shift 2 ;;
    --stale-hours) stale_h=${2:-}; shift 2 ;;
    --route-low) route_low=${2:-}; shift 2 ;;
    --route-cap) route_cap=${2:-}; shift 2 ;;
    --route-hours) route_h=${2:-}; shift 2 ;;
    --route-again-hours) route_again_h=${2:-}; shift 2 ;;
    --dry-run) dry=yes; shift ;;
    -h | --help) orch_usage; exit 0 ;;
    *) echo "travel-cycle.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done
for v in "$merge_cap" "$review_cap" "$repair_cap" "$busy" "$stale_h" "${route_low:-0}" "$route_cap" "$route_h" "$route_again_h"; do
  [[ "$v" =~ ^[0-9]+$ ]] || { echo "travel-cycle.sh: caps and --stale-hours must be numbers" >&2; exit 2; }
done
route_low=${route_low:-$((busy * 2))}
[[ "$repo" == */* && -n "$store" && -n "$holder" ]] || { echo "travel-cycle.sh: --repo, --store and --holder are required" >&2; exit 2; }
[[ -n "$app" ]] || orch_app_login_into app "$repo"
[[ -d "$store/.git" ]] || { echo "travel-cycle.sh: --store must be a checkout of the state store" >&2; exit 2; }
export ORCHESTRATE_STATE_DIR=$store ORCHESTRATE_GH_API=${ORCHESTRATE_GH_API:-rest}
ns=${repo//\//__} sdir="$store/$ns"
now=$(orch_now)
merged=0 reviews=0 repairs=0 dispatched=0 main=unknown leased=no lost_rows=0

ts() { orch_run travel-store.sh "$@" --store "$store" --repo "$repo"; }
say() { printf '%s\n' "$*"; }
journal() { # ACTION DETAIL
  [[ "$dry" == yes ]] || ts journal --actor "$holder" --action "$1" --detail "$2" >/dev/null || lost_rows=$((lost_rows + 1))
}
# release: give the lease back, once; what went wrong, if anything, goes in $store_note.
store_note=""
release() {
  [[ "$leased" == yes ]] || return 0
  leased=no
  local rc=0; ts lease release --holder "$holder" >/dev/null || rc=$?
  case "$rc" in 0) ;; 4) store_note=lease-lost ;; *) store_note=lease-not-released ;; esac
}
finish() {
  release
  ((lost_rows == 0)) || store_note="${store_note:+$store_note,}journal-rows-lost:$lost_rows"
  say "pass merged=$merged reviews=$reviews repairs=$repairs dispatched=$dispatched main=$main${1:+ skipped=$1}${store_note:+ store=$store_note}"
  exit 0
}
read_json() { orch_run gh-read.sh --json -- api "$1" 2>/dev/null; }
# write ARGS...: a GitHub write (gh api ...), or its `would` line under --dry-run.
write() { if [[ "$dry" == yes ]]; then say "would gh $*"; else gh "$@" >/dev/null; fi; }
add_label() { write api -X POST "repos/$repo/issues/$1/labels" -f "labels[]=$2"; }
remove_label() { write api -X DELETE "repos/$repo/issues/$1/labels/$2"; }

# --- 1 lease -----------------------------------------------------------------------------------
mode=$(ts mode) || { echo "travel-cycle.sh: the store could not be read" >&2; exit 3; }
[[ "$mode" == traveling ]] || finish mode-local
if [[ "$dry" == no ]]; then
  rc=0; err=$(ts lease take --holder "$holder" 2>&1 >/dev/null) || rc=$?
  case "$rc" in 0) ;; 4) finish lease-held ;; *) printf '%s\n' "$err" >&2; finish store-unwritable ;; esac
  leased=yes
  trap release EXIT   # a pass that dies before finish
fi

# --- 2 main health -------------------------------------------------------------------------------
rc=0; health=$(orch_run main-health.sh --repo "$repo" 2>/dev/null) || rc=$?
case "$rc" in 0) main=green ;; 1) main=red ;; *) main=unknown ;; esac
say "main $main"
# Red: one open main-red issue names the red runs and carries cloud-triage, which fires the
# worker-triage routine (Sonnet). A new set of red runs comments on that issue and re-adds the
# label; the same runs seen again do nothing, so frequent passes file nothing twice.
if [[ "$main" == red ]]; then
  red_runs=$(grep -oE '\([0-9]+\)' <<<"$health" | tr -d '()' | sort -u | paste -sd, - || true)
  seen=$(awk -F'\t' '$3 == "main-red" { d = $4 } END { print d }' "$sdir/journal.tsv" 2>/dev/null || true)
  if [[ -n "$red_runs" && "$seen" != *"runs=$red_runs" ]]; then
    links=$(tr ',' '\n' <<<"$red_runs" | sed "s|^|- https://github.com/$repo/actions/runs/|")
    text=$(printf 'The default branch is red (main-health.sh, traveling mode):\n\n`%s`\n\nRed runs:\n%s\n\nworker-triage reads these runs and comments with a diagnosis.' "$health" "$links")
    issue=$(orch_run gh-issues.sh issues --repo "$repo" --label main-red --fields number,labels --limit 20 2>/dev/null |
      jq -r '[.[] | select(any(.labels[]?; .name == "main-red"))] | first | .number // empty' 2>/dev/null || true)
    if [[ "$dry" == yes ]]; then
      say "would ${issue:+comment on #$issue and }file or label the main-red issue for runs $red_runs"
    elif [[ -n "$issue" ]]; then
      gh api -X POST "repos/$repo/issues/$issue/comments" -f body="$text" >/dev/null 2>&1 || true
      remove_label "$issue" cloud-triage 2>/dev/null || true
      add_label "$issue" cloud-triage || true
    else
      issue=$(gh api -X POST "repos/$repo/issues" -f title="main is red: $(grep -oE '[^ ]+=(failure|timed_out|startup_failure|cancelled|action_required)' <<<"$health" | cut -d= -f1 | paste -sd, -)" \
        -f body="$text" -f "labels[]=main-red" -f "labels[]=cloud-triage" --jq .number 2>/dev/null || true)
    fi
    [[ "$dry" == yes ]] || { journal main-red "issue=${issue:-?} runs=$red_runs"; say "main-red issue #${issue:-?} runs=$red_runs"; }
  fi
fi

# --- reads shared by every step ------------------------------------------------------------------
# The owner's PRs and Dependabot's: both pass the same readiness, review and merge rules.
authors=(--author app/dependabot)
if me=$(orch_author 2>/dev/null) && [[ -n "$me" ]]; then authors=(--author "$me" "${authors[@]}"); fi
prs=$(orch_run gh-issues.sh prs-open --repo "$repo" --limit 300 \
  --fields number,headRefName,labels,updatedAt,body,closingIssuesReferences,isDraft 2>/dev/null) ||
  { echo "travel-cycle.sh: open PRs unreadable" >&2; exit 3; }
# orchestrate/review is what this pass asks for (step 5) and checks itself (step 4: App success at
# the head), so it is no gate on readiness here: with the travel guard on it is a required check,
# and counting it would leave every PR BLOCK, never labelled for review, never merged (#610).
# --judged adds column 7: what a SKIP row (held, review-flagged) would be without its exclusion,
# with a BLOCK's reasons, so the repair step sees a held PR's conflict or failing check.
# --answered-threads: a thread the PR's author answered (the repair worker cannot resolve it over
# REST) no longer blocks; the review that follows judges each answer.
rows=$(orch_run pr-ready.sh --repo "$repo" --ignore-check orchestrate/review --judged --answered-threads "${authors[@]}" 2>/dev/null) || rows=""
held=$(orch_run hold.sh prs --repo "$repo" 2>/dev/null || true)
has_label() { jq -e --argjson n "$1" --arg l "$2" '.[] | select(.number == $n) | any(.labels[]?; .name == $l)' <<<"$prs" >/dev/null 2>&1; }
# app_state SHA: the newest orchestrate/review the App posted on SHA (success, failure, ...), or none.
app_state() { local a; a=$(app_status "$1"); printf '%s\n' "${a%%$'\t'*}"; }
# app_status SHA: that status as "state<TAB>time" (time empty when none).
app_status() {
  read_json "repos/$repo/commits/$1/statuses?per_page=100" | jq -r --arg a "$app" \
    '[.[]? | select(.context == "orchestrate/review" and .creator.login == $a)] | sort_by(.updated_at // .created_at) | last
     | "\(.state // "none")\t\(.updated_at // .created_at // "")"' 2>/dev/null || printf 'none\t\n'
}
# answered_at JUDGED: the answered:<time> token pr-ready.sh --answered-threads puts in column 7, or
# empty. A row with one is READY only because the PR's author answered a thread, and that answer
# has not been reviewed unless the App's status is newer than it.
answered_at() { [[ " $1 " =~ \ answered:([^ ]+)\  ]] && printf '%s' "${BASH_REMATCH[1]}" || true; }
review_covers() { # SHA ANSWERED: the App's status at SHA is success and newer than ANSWERED (empty: any)
  local a; a=$(app_status "$1")
  [[ "${a%%$'\t'*}" == success ]] || return 1
  [[ -z "$2" ]] || [[ "$2" != "?" && "${a#*$'\t'}" > "$2" ]]
}

# --- 3 settle ------------------------------------------------------------------------------------
[[ "$dry" == yes ]] || orch_run review-ledger.sh settle --repo "$repo" >/dev/null 2>&1 || true
# A worker that ends without its REPAIR-END comment leaves the repair in flight for good: every ship
# is then refused and the PR never merges. Its label gone (removed by the worker, or as stale
# below) and --stale-hours passed, the repair is over. The hold stays until a review says ship.
while IFS=$'\t' read -r n session since; do
  [[ "$n" =~ ^[0-9]+$ && "$session" == label:cloud-repair ]] || continue
  jq -e --argjson n "$n" 'any(.[]; .number == $n)' <<<"$prs" >/dev/null 2>&1 || continue
  has_label "$n" cloud-repair && continue
  age=$(( (now - $(jq -rn --arg t "$since" '$t | fromdateiso8601' 2>/dev/null || echo "$now")) / 3600 ))
  ((age >= stale_h)) || continue
  if [[ "$dry" == yes ]]; then say "would end the repair on #$n (${age}h, label gone)"; continue; fi
  orch_run review-ledger.sh repaired --repo "$repo" --pr "$n" --session "$session" --note "no REPAIR-END comment; cloud-repair label gone" >/dev/null 2>&1 || continue
  say "repair on #$n ended (${age}h, label gone, no REPAIR-END)"
  journal repair-ended "item=$n idle_h=$age"
done < <(orch_run review-ledger.sh inflight --repo "$repo" 2>/dev/null || true)
while IFS=$'\t' read -r n verdict head _; do
  [[ "$n" =~ ^[0-9]+$ && "$head" =~ ^[0-9a-f]{7,40}$ ]] || continue
  st=$(app_state "$head")
  case "$st" in success) want=ship ;; failure) want=fix-first ;; *) continue ;; esac
  last=$(orch_run review-ledger.sh latest --repo "$repo" --pr "$n" 2>/dev/null | awk -F'\t' '{ print $3 "\t" $4 }' || true)
  [[ "$last" != "$want	$head" ]] || continue
  if [[ "$dry" == yes ]]; then say "would review-ledger.sh record --pr $n --verdict $want --head $head"
  else orch_run review-ledger.sh record --repo "$repo" --pr "$n" --verdict "$want" --head "$head" --note "orchestrate/review from $app" >/dev/null 2>&1 || true; fi
  journal verdict-mirrored "pr=$n verdict=$want head=${head:0:9}"
done <<<"$rows"
# Earlier merge requests that GitHub now shows merged.
if [[ -f "$sdir/journal.tsv" ]]; then
  while read -r n; do
    [[ -n "$n" ]] || continue
    state=$(read_json "repos/$repo/pulls/$n" | jq -r 'if .merged then "merged" else .state end' 2>/dev/null || echo unknown)
    [[ "$state" != merged ]] || { say "merged #$n (confirmed)"; journal merged "pr=$n"; }
  done < <(awk -F'\t' '$3 == "merge-request" { split($4, a, " "); sub("pr=", "", a[1]); req[a[1]] = 1 }
    $3 == "merged" { split($4, a, " "); sub("pr=", "", a[1]); delete req[a[1]] } END { for (p in req) print p }' "$sdir/journal.tsv")
fi
# Worker labels with no activity for --stale-hours: remove them, once.
for label in cloud-dispatch cloud-repair cloud-review; do
  items=$(orch_run gh-issues.sh issues --repo "$repo" --label "$label" --fields number,updatedAt --limit 100 2>/dev/null || echo '[]')
  items=$(jq -c --argjson p "$(jq -c --arg l "$label" '[.[] | select(any(.labels[]?; .name == $l)) | {number, updatedAt}]' <<<"$prs")" '. + $p | unique_by(.number)' <<<"$items" 2>/dev/null || echo '[]')
  while IFS=$'\t' read -r n upd; do
    [[ "$n" =~ ^[0-9]+$ ]] || continue
    age=$(( (now - $(jq -rn --arg t "$upd" '$t | fromdateiso8601' 2>/dev/null || echo "$now")) / 3600 ))
    ((age >= stale_h)) || continue
    say "stale $label on #$n (${age}h idle): removed"
    remove_label "$n" "$label"
    journal label-stale "item=$n label=$label idle_h=$age"
  done < <(jq -r '.[] | "\(.number)\t\(.updatedAt)"' <<<"$items" 2>/dev/null)
done
# cloud-dispatched: worker-implement swaps cloud-dispatch for it, and a "Part of #N" PR leaves the
# issue open when it merges, so nothing else ever removes it and the issue is never dispatched
# again. Its PR is on work/<N>-auto (the implement brief's branch). An open PR keeps the label. A
# PR there that merged after the issue's latest dispatch clears it (cloud-ready stays: what is left
# is still to do); one merged before it is the previous round's, and the worker of this round may
# still be running. With neither, and no open PR naming #N in its body, the label is cleared once
# the issue is --stale-hours idle (its last update is no earlier than the label).
dispatched_at() { # N: the latest dispatch of N (the journal, else the label's timeline event), or empty
  local t=""
  [[ ! -f "$sdir/journal.tsv" ]] ||
    t=$(awk -F'\t' -v d="item=$1 label=cloud-dispatch" '$3 == "label" && $4 == d { t = $1 } END { print t }' "$sdir/journal.tsv")
  [[ -n "$t" ]] || t=$(read_json "repos/$repo/issues/$1/events?per_page=100" | jq -r '[.[]? | select(.event == "labeled"
    and ((.label.name // "") | IN("cloud-dispatch", "cloud-dispatched"))) | .created_at] | last // empty' 2>/dev/null || true)
  printf '%s' "$t"
}
named_by_open_pr() { # N: an open PR's body names #N (Part of, Closes, Fixes, Refs ...)
  jq -e --argjson n "$1" 'any(.[]; any(.closingIssuesReferences[]?; .number == $n)
    or ((.body // "") | test("(^|[^0-9A-Za-z_&])#\($n)([^0-9]|$)")))' <<<"$prs" >/dev/null 2>&1
}
cleared=""
items=$(orch_run gh-issues.sh issues --repo "$repo" --label cloud-dispatched --fields number,labels,updatedAt --limit 100 2>/dev/null || echo '[]')
while IFS=$'\t' read -r n upd; do
  [[ "$n" =~ ^[0-9]+$ ]] || continue
  jq -e --arg b "work/$n-auto" 'any(.[]; .headRefName == $b)' <<<"$prs" >/dev/null 2>&1 && continue
  merged_prs=$(read_json "repos/$repo/pulls?state=closed&head=${repo%%/*}:work/$n-auto&per_page=10" |
    jq -c '[.[]? | select(.merged_at != null) | {number, merged_at}]' 2>/dev/null || echo '[]')
  mp=""
  if [[ "$merged_prs" != "[]" && -n "$merged_prs" ]]; then
    since=$(dispatched_at "$n")
    # The dispatch time unknown: no merge counts (the stale rule below still applies).
    [[ -z "$since" ]] || mp=$(jq -r --arg t "$since" '[.[] | select(.merged_at > $t) | .number] | first // empty' <<<"$merged_prs" 2>/dev/null || true)
  fi
  if [[ "$mp" =~ ^[0-9]+$ ]]; then
    say "cloud-dispatched on #$n: PR #$mp merged, removed"
    remove_label "$n" cloud-dispatched
    journal label-cleared "item=$n label=cloud-dispatched pr=$mp merged"
  else
    age=$(( (now - $(jq -rn --arg t "$upd" '$t | fromdateiso8601' 2>/dev/null || echo "$now")) / 3600 ))
    ((age >= stale_h)) || continue
    named_by_open_pr "$n" && continue
    say "stale cloud-dispatched on #$n (${age}h idle, no open PR): removed"
    remove_label "$n" cloud-dispatched
    journal label-stale "item=$n label=cloud-dispatched idle_h=$age"
  fi
  cleared+="$n "
done < <(jq -r '.[] | select(any(.labels[]?; .name == "cloud-dispatched")) | "\(.number)\t\(.updatedAt)"' <<<"$items" 2>/dev/null)

# --- 4 merge ---------------------------------------------------------------------------------------
# Main's state never gates this step (forward-fix.md): the PR's own checks (READY) and its review
# are the merge gate; a red main is fixed forward by the one lane holding the main-red issue.
while IFS=$'\t' read -r n verdict head _ _ _ judged; do
  ((merged < merge_cap)) || break
  # pr-ready.sh prints the head abbreviated (9 characters). The merge takes the full SHA, so read
  # it from the PR and require it to extend the row's head: a head that moved since is no merge.
  [[ "$verdict" == READY && "$head" =~ ^[0-9a-f]{7,40}$ ]] || continue
  grep -qx "$n" <<<"$held" && continue
  full=$(read_json "repos/$repo/pulls/$n" | jq -r '.head.sha // empty' 2>/dev/null || true)
  [[ "$full" =~ ^[0-9a-f]{40}$ && "$full" == "$head"* ]] || continue
  head=$full
  # Success at the head, and newer than every answering reply the row's readiness counted.
  review_covers "$head" "$(answered_at "${judged:-}")" || continue
  [[ "$(orch_run review-ledger.sh latest --repo "$repo" --pr "$n" 2>/dev/null | cut -f3)" == ship ]] || continue
  [[ -z "$(orch_run review-ledger.sh inflight --repo "$repo" --pr "$n" 2>/dev/null)" ]] || continue
  if [[ "$dry" == yes ]]; then say "would app-broker.sh merge --pr $n --sha $head"
  else orch_run app-broker.sh merge --repo "$repo" --pr "$n" --sha "$head" >/dev/null 2>&1 || { say "merge request for #$n refused"; continue; }; fi
  journal merge-request "pr=$n sha=${head:0:9}"
  say "merge requested #$n"
  merged=$((merged + 1))
done <<<"$rows"

# --- 5 review --------------------------------------------------------------------------------------
# A repair holds its PR until a review says ship (review-ledger.sh repair: hold until review-ship),
# and pr-ready.sh shows a held PR as SKIP. Such a PR, otherwise READY, is exactly what this step
# must review: skipping it would leave the hold waiting on a review that is never asked for.
review_held=$(orch_run hold.sh list --repo "$repo" 2>/dev/null | awk -F'\t' '$2 == "review-ship" { print $1 }' || true)
while IFS=$'\t' read -r n verdict head _ _ detail judged; do
  ((reviews < review_cap)) || break
  [[ "$head" =~ ^[0-9a-f]{7,40}$ ]] || continue
  if [[ "$verdict" == SKIP && "$detail" == "hold ready-but-skipped"* ]] && grep -qx "$n" <<<"$review_held"; then :
  elif [[ "$verdict" != READY ]]; then continue; fi
  has_label "$n" cloud-review && continue
  # No App verdict at the head, or (an answered thread) none newer than the newest answer: a reply
  # with no push leaves the head's earlier verdict in place, and that answer still needs a review.
  # A verdict of any kind posted after the answer has judged it: a failure goes to step 6, not to
  # another review of the same head. An answer with no time (`?`) waits for the host.
  at=$(answered_at "${judged:-}")
  st=$(app_status "$head")
  if [[ "${st%%$'\t'*}" == none ]]; then :
  elif [[ -n "$at" && "$at" != "?" && ! "${st#*$'\t'}" > "$at" ]]; then :
  else continue; fi
  add_label "$n" cloud-review
  journal label "item=$n label=cloud-review head=${head:0:9}"
  say "review #$n"
  reviews=$((reviews + 1))
done <<<"$rows"

# --- 6 repair --------------------------------------------------------------------------------------
recent_repair() { # N: a cloud-repair label added in the last hour, per the journal
  [[ -f "$sdir/journal.tsv" ]] || return 1
  awk -F'\t' -v n="item=$1 " -v since="$(orch_iso $((now - 3600)))" '$1 >= since && $3 == "label" && index($4 " ", n) == 1 && $4 ~ /label=cloud-repair/ { f = 1 } END { exit !f }' "$sdir/journal.tsv"
}
# head_repaired N HEAD [threads]: a cloud-repair label was ever journaled for N at HEAD (its first 9
# characters). A threads repair only answers threads, so it counts for another threads repair alone:
# a review that finds the answer inadequate still gets its own fix-first repair at that head.
head_repaired() {
  [[ -f "$sdir/journal.tsv" ]] || return 1
  awk -F'\t' -v n="item=$1 " -v h="head=${2:0:9}" -v t="${3:-}" '(t != "" || $4 !~ / kind=threads$/) && $3 == "label" && index($4 " ", n) == 1 && $4 ~ /label=cloud-repair/ && index($4 " ", h " ") { f = 1 } END { exit !f }' "$sdir/journal.tsv"
}
# A fix-first verdict is a failing commit status, not a failing check run, and readiness ignores
# orchestrate/review (#610), so the row alone never shows it: read the App's status at the head
# (#647). It needs one repair per head: a repair that pushes nothing is not sent again. Once the
# ledger mirrors the verdict, pr-ready.sh shows the PR as SKIP review:fix-first, and a repaired PR
# as SKIP hold (review-ship): both count. Forks, label exclusions and other holds do not.
fix_first_candidate() { # N VERDICT DETAIL
  case "$2" in
    READY | BEHIND | WAIT | BLOCK) return 0 ;;
    SKIP) [[ "${3%% *}" == review:stale || "${3%% *}" == review:fix-first || "$3" == draft* ]] ||
      { [[ "$3" == hold* ]] && grep -qx "$1" <<<"$review_held"; } ;;
    *) return 1 ;;
  esac
}
# A review-flagged PR (SKIP review:stale, review:fix-first) or one held until review-ship by a
# repair (SKIP hold) shows its exclusion, not its checks: column 7 (pr-ready.sh --judged) keeps
# what it would be without it. Conflicting or failing there, it needs the repair as much as a BLOCK
# row does, and a review would never see it READY; it is repaired once per head. A hold the owner
# set (the hold label, or any other hold-file entry) and the verdicts rethink and fixing are never
# repaired. A BLOCK row whose only blocker is unresolved review threads is repaired once per head
# with no review-ship hold: the worker answers the threads, pr-ready.sh --answered-threads then
# lets the PR go READY, and the review routine judges the answers. A repair in flight
# (review-ledger.sh inflight) is never doubled. A Dependabot PR is never pushed to: on a conflict
# it is asked to rebase itself (@dependabot rebase, once per head); anything else waits for the host.
judged_broken() { # JUDGED: a judged BLOCK with a failing check or a conflict
  [[ "$1" == "BLOCK "* && " $1 " == *" fail:"* ]] || [[ "$1" == "BLOCK "* && " $1 " == *" conflict "* ]]
}
is_dependabot() { jq -e --argjson n "$1" 'any(.[]; .number == $n and ((.headRefName // "") | startswith("dependabot/")))' <<<"$prs" >/dev/null 2>&1; }
rebase_asked() { # N HEAD: @dependabot rebase was journaled for N at HEAD
  [[ -f "$sdir/journal.tsv" ]] || return 1
  awk -F'\t' -v d="item=$1 head=${2:0:9}" '$3 == "dependabot-rebase" && $4 == d { f = 1 } END { exit !f }' "$sdir/journal.tsv"
}
while IFS=$'\t' read -r n verdict head mergeable _ detail judged; do
  ((repairs < repair_cap)) || break
  [[ "$n" =~ ^[0-9]+$ ]] || continue
  has_label "$n" cloud-repair && continue
  has_label "$n" hold && continue
  kind=""
  if [[ "$verdict" == BLOCK && ("$detail" == *fail:* || "$mergeable" == CONFLICTING) ]]; then kind=check
  elif [[ "$verdict" == SKIP ]] && judged_broken "${judged:-}" &&
    { [[ "${detail%% *}" == review:stale || "${detail%% *}" == review:fix-first ]] ||
      { [[ "${detail%% *}" == hold ]] && grep -qx "$n" <<<"$review_held"; }; }; then kind=judged
  elif [[ "$verdict" == BLOCK && "$detail" =~ ^threads=[1-9][0-9]*$ ]]; then
    # Not while a review runs: its verdict could be posted after a reply it never read.
    has_label "$n" cloud-review && continue
    kind=threads
  elif fix_first_candidate "$n" "$verdict" "$detail" && [[ "$head" =~ ^[0-9a-f]{7,40}$ ]] && ! head_repaired "$n" "$head" &&
    [[ "$(app_state "$head")" == failure ]]; then kind=fix-first
  else continue; fi
  if is_dependabot "$n"; then
    if [[ ("$mergeable" == CONFLICTING || " ${judged:-} " == *" conflict "*) && "$head" =~ ^[0-9a-f]{7,40}$ ]] && ! rebase_asked "$n" "$head"; then
      write api -X POST "repos/$repo/issues/$n/comments" -f body="@dependabot rebase"
      journal dependabot-rebase "item=$n head=${head:0:9}"
      say "dependabot rebase #$n"
    fi
    continue
  fi
  if [[ "$kind" == judged || "$kind" == threads ]]; then
    if [[ ! "$head" =~ ^[0-9a-f]{7,40}$ ]] || head_repaired "$n" "$head" "${kind#judged}"; then continue; fi
  fi
  [[ -z "$(orch_run review-ledger.sh inflight --repo "$repo" --pr "$n" 2>/dev/null)" ]] || continue
  recent_repair "$n" && continue
  add_label "$n" cloud-repair
  if [[ "$kind" != threads && "$dry" == no ]]; then
    orch_run review-ledger.sh repair --repo "$repo" --pr "$n" --session "label:cloud-repair" >/dev/null 2>&1 || true
  fi
  journal label "item=$n label=cloud-repair head=${head:0:9}${kind:+ kind=$kind}"
  say "repair #$n"
  repairs=$((repairs + 1))
done <<<"$rows"

# --- 7 dispatch ------------------------------------------------------------------------------------
live=$(jq '[.[] | select(any(.labels[]?; .name == "cloud-repair" or .name == "cloud-review"))] | length' <<<"$prs")
issues=$(orch_run gh-issues.sh issues --repo "$repo" --limit 1000 --fields number,labels,author,assignees 2>/dev/null) || issues='[]'
# The cloud-dispatched labels step 3 removed count as gone, even where the list still shows them.
issues=$(jq -c --arg c "$cleared" '($c | split(" ") | map(select(. != "") | tonumber)) as $c
  | map(if (.number as $n | $c | index($n)) then .labels |= map(select(.name != "cloud-dispatched")) else . end)' <<<"$issues" 2>/dev/null) || issues='[]'
live=$((live + $(jq '[.[] | select(any(.labels[]?; .name == "cloud-dispatch" or .name == "cloud-dispatched"))] | length' <<<"$issues")))
closed_by=$(jq -r '[.[] | .closingIssuesReferences[]?.number] | unique | .[]' <<<"$prs")
candidates=$(jq -r --arg l "$ready_label" '.[] | select(any(.labels[]?; .name == $l))
  | select(all(.labels[]?; .name != "cloud-dispatch" and .name != "cloud-dispatched")) | .number' <<<"$issues" | sort -n)
unavailable=0   # candidates with an open PR closing them, or found blocked
while read -r n; do
  [[ "$n" =~ ^[0-9]+$ ]] || continue
  if grep -qx "$n" <<<"$closed_by"; then unavailable=$((unavailable + 1)); continue; fi
  ((live < busy)) || continue
  orch_run open-blockers.sh --repo "$repo" "$n" >/dev/null 2>&1 || { unavailable=$((unavailable + 1)); continue; }
  add_label "$n" cloud-dispatch
  journal label "item=$n label=cloud-dispatch"
  say "dispatch #$n"
  dispatched=$((dispatched + 1)) live=$((live + 1))
done <<<"$candidates"

# --- 7b route ---------------------------------------------------------------------------------------
# Nothing else routes issues while the host is off (routing.md): once the ready queue drains,
# dispatch stops, however large the unrouted backlog (#672). Routing is judgment, so this pass only
# notices the need and hands a bounded batch to worker-triage, the way step 2 hands it a red main.
supply=$(($(grep -c . <<<"$candidates" || true) - dispatched - unavailable))
if ((supply < route_low)); then
  # Not routable: routed already (hive-ready too), a skip label (issue-route.sh's defaults), the
  # owner's exclusion, or the orchestrator's own issues.
  exclude=(physical-device needs-human blocked desktop epic needs-decision "${ORCHESTRATE_VERIFY_ON_MAIN_LABEL:-verify-on-main}"
    route:parked main-red route-request hold cloud-dispatch cloud-dispatched cloud-triage)
  if [[ -s "$sdir/route-exclude" ]]; then
    while IFS= read -r l; do exclude+=("$l"); done < <(sed -E 's/#.*//; s/^[[:space:]]+//; s/[[:space:]]+$//' "$sdir/route-exclude" | awk 'NF')
  fi
  # GitHub label names ignore case, so the comparison does too.
  ex_json=$(printf '%s\n' "${exclude[@]}" | jq -R ascii_downcase | jq -sc .)
  # Numbers asked for lately: an issue triage leaves unrouted (done, needs a decision) gets no mark,
  # and would otherwise stay the oldest and fill every batch. cloud-triage still on the request means
  # its run failed, so that last batch may go again, after everything not asked for yet.
  req=$(jq -r '[.[] | select(any(.labels[]?; .name == "route-request"))] | sort_by(.number) | first // empty
    | "\(.number) \(any(.labels[]?; .name == "cloud-triage"))"' <<<"$issues" 2>/dev/null || true)
  retry='[]'
  [[ "$req" != *" true" ]] || retry=$(awk -F'\t' '$3 == "route-request" { d = $4 } END { sub(/.*batch=/, "", d); gsub(/,/, "\n", d); print d }' \
    "$sdir/journal.tsv" 2>/dev/null | jq -R 'tonumber? // empty' | jq -sc .) || retry='[]'
  # A request journaled "unlabelled" (comment posted, cloud-triage refused) never started a run: not asked.
  asked=$(awk -F'\t' -v t="$(orch_iso $((now - route_again_h * 3600)))" '$3 == "route-request" && $1 > t && $4 !~ / unlabelled=yes /{
      sub(/.*batch=/, "", $4); gsub(/,/, "\n", $4); print $4 }' "$sdir/journal.tsv" 2>/dev/null | jq -R 'tonumber? // empty' | jq -sc .) || asked='[]'
  # Only issues we opened: on a public repository a stranger's issue must not reach a worker unattended.
  ours=$(printf '%s\n' "$me" "${repo%%/*}" "$app" 'github-actions[bot]' | jq -R . | jq -sc .)
  batch=$(jq -r --argjson ex "$ex_json" --argjson asked "$asked" --argjson retry "$retry" --argjson ours "$ours" --slurpfile p <(printf '%s\n' "$prs") '
      # gh names an App `app/X` over GraphQL and `X[bot]` over REST; a plain user X is neither.
      def who: (. // "") | ascii_downcase | if startswith("app/") then .[4:] + "[bot]" else . end;
      ($ours | map(who) | map(select(. != ""))) as $ours
      | ([$p[0][].closingIssuesReferences[]?.number] + [$p[0][] | select((.headRefName // "") | startswith("dependabot/") | not) | .body // "" | scan("(?:^|[^0-9A-Za-z_&])#([0-9]+)") | .[0] | tonumber]) as $claimed
      | [.[] | select(.number as $n | (($asked - $retry) + $claimed) | index([$n]) | not)
        | select((.author.login | who) as $a | $ours | index([$a])) | select((.assignees // []) == [])
        | select(all(.labels[]?.name | ascii_downcase; . != "cloud-ready" and . != "hive-ready"
      and (startswith("needs-local:") | not) and (. as $x | $ex | index([$x]) | not))) | .number] | sort_by([(. as $n | $retry | index([$n]) != null), .]) | .[]' <<<"$issues" |
    head -n "$route_cap" | paste -sd, - || true)
  last=$(awk -F'\t' '$3 == "route-request" { t = $1 } END { print t }' "$sdir/journal.tsv" 2>/dev/null || true)
  if [[ -z "$batch" ]]; then say "route supply=$supply: nothing unrouted to route"
  elif [[ -n "$last" && "$last" > "$(orch_iso $((now - route_h * 3600)))" ]]; then
    if [[ "$req" == *" true" ]]; then say "route supply=$supply: request #${req%% *} still in flight"
    else say "route supply=$supply: last request at $last"; fi
  else
    issue=${req%% *} unlabelled=""
    text=$(printf 'Traveling mode is short of routed work: %s dispatchable `%s` issues, fewer than %s (travel-cycle.sh).\n\nRoute these unrouted open issues, oldest first, at most %s: %s\n\nExcluded from routing (never route an issue carrying one): %s.\n\nworker-triage routes each with issue-route.sh set and comments a summary here.' \
      "$supply" "$ready_label" "$route_low" "$route_cap" "$batch" "$(printf '%s\n' "${exclude[@]}" | paste -sd, - | sed 's/,/, /g')")
    if [[ "$dry" == yes ]]; then
      say "would ${issue:+comment on #$issue and }file or label the route-request issue for $batch"
    elif [[ -n "$issue" ]]; then
      # Still labelled after --route-hours: that run failed. Only adding the label starts another.
      if [[ "$req" == *" true" ]]; then remove_label "$issue" cloud-triage 2>/dev/null || true; fi
      if gh api -X POST "repos/$repo/issues/$issue/comments" -f body="$text" >/dev/null 2>&1; then
        # Journaled either way, so a label GitHub refuses does not bring a comment every pass.
        add_label "$issue" cloud-triage 2>/dev/null || { unlabelled=" unlabelled=yes"; say "route: cloud-triage could not be added to #$issue"; }
      else issue=""; fi
    else
      issue=$(gh api -X POST "repos/$repo/issues" -f title="Route unrouted issues (traveling mode)" \
        -f body="$text" -f "labels[]=route-request" -f "labels[]=cloud-triage" --jq .number 2>/dev/null || true)
    fi
    if [[ "$dry" == yes ]]; then :
    elif [[ ! "$issue" =~ ^[0-9]+$ ]]; then say "route supply=$supply: the request could not be posted; the next pass tries again"
    else journal route-request "issue=$issue supply=$supply${unlabelled} batch=$batch"; say "route-request issue #$issue supply=$supply batch=$batch"; fi
  fi
fi

# --- 8 hygiene -------------------------------------------------------------------------------------
while IFS=$'\t' read -r n; do
  [[ "$n" =~ ^[0-9]+$ ]] || continue
  body=$(jq -r --argjson n "$n" '.[] | select(.number == $n) | .body // ""' <<<"$prs")
  clean=$(grep -viE '^(co-authored-by:|.*generated with \[?claude)' <<<"$body" || true)
  [[ "$clean" != "$body" ]] || continue
  if [[ "$dry" == yes ]]; then say "would strip attribution from #$n"
  else gh api -X PATCH "repos/$repo/pulls/$n" -f body="$clean" >/dev/null || continue; fi
  journal hygiene "pr=$n stripped=attribution"
done < <(jq -r '.[] | select((.headRefName // "") | test("^work/[0-9]+-auto")) | .number' <<<"$prs")

# --- 9 release -------------------------------------------------------------------------------------
journal pass "merged=$merged reviews=$reviews repairs=$repairs dispatched=$dispatched main=$main"
finish
