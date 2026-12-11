#!/usr/bin/env bash
# Serial local merge queue: bring each queued branch up to date with the default branch (through
# regen-merge.sh, so conflicts only in generated files are regenerated, not parked), run a
# check command, push, open a PR if needed, wait for fresh readiness evidence, and merge it through
# pr-merge.sh. One pass per `run-once`; there is no daemon and no sleep loop, so no role polls.
# Base-merge conflicts (#560): regen-merge.sh runs first, as the one base merge. Only when it refuses
# a conflict (exit 3) and every conflicted path (`git merge-tree`, nothing written; its errors go to
# the item's log, #576) is a registry file, a path matching a merge-sensitive pattern (<state
# dir>/merge-sensitive and ORCHESTRATE_MERGE_SENSITIVE, read as registry-merge.sh reads them), and
# none of them is also a generated file (a glob of generated-files.tsv, as regen-merge.sh reads it:
# that one is parked `conflict`, "<paths>: a registry file and a generated file, not row-merged
# without regenerating", #576), does registry-merge.sh merge
# the base again: exit 0 continues as a clean merge; 3-6 park `conflict` with its last line as the
# reason (after the supersede check below), 7 or anything else `error`; it has already aborted, so
# the branch is left at its pre-merge HEAD. No pattern configured: it is never called; a clean
# merge never calls it. Why this order: each script makes its own whole merge from a clean
# worktree and aborts on any conflicted path outside its own set, so they cannot be chained on one
# merge. Regenerating first keeps today's path for generated-only conflicts and keeps
# registry-merge.sh's row merge off generated files; a conflict spanning generated and registry
# files (or any other file) is parked `conflict` as before, for a conflict lane.
#
# Usage: merge-queue.sh <add|run-once|status|retry|parent> [--repo OWNER/REPO] [options]
#   add       --id ID --worktree DIR --branch B --title T --body-file F [--requires ID,ID|-|auto]
#             Appends a row to <state dir>/merge-queue/queue.tsv. A duplicate id is refused.
#             `--requires auto` depends on the queued item whose branch is `parent B`.
#   run-once  Refresh main health (reported as `main: ...`; red or unknown holds nothing,
#             forward-fix.md), then process eligible items in file order, serially, until the
#             pass ends. An item runs when it has no outcome (or `waiting` or `held`) and every id
#             in `requires` has outcome `merged`.
#   status    One line per item: id, outcome (or `pending` / `blocked:<ids>`), branch.
#   retry ID  Clear a non-merged outcome so the next run-once picks the item up again.
#   parent B  Print the branch B stacks on: `name-3` -> `name-2`, `name-2` -> `name`, else nothing.
# Outcomes in <state dir>/merge-queue/<id>.outcome (the reason follows on the next line):
#   merged     done; the only outcome that satisfies a dependent
#   waiting    pushed, but not merged yet: checks pending or not reported, mergeability unknown,
#              GitHub not yet showing the pushed head, a merge queued on GitHub, a merge whose
#              outcome could not be read back (pr-merge.sh exit 9 with no `nothing was attempted`),
#              a merge pending after a 5xx or "already in progress" (an outage also stops the
#              pass: `paused:`, exit 0), a merge refused
#              because the PR touches a merge-sensitive path and the base moved past it (the next
#              pass merges the base in again, re-runs the check and pushes, so it merges only
#              after a fresh green run) or because another merge holds that path's lock, a merge
#              refused for want of a bot review, or a transient read failure. The next run-once
#              first re-checks the item's known PR (MERGED -> merged, without any new push, PR or
#              merge), then resumes, skipping the base merge, check and push when nothing moved,
#              or when the base moved only outside the protected paths (merge-sensitive patterns
#              and shared manifests, `merge-sensitive.sh drift`): unrelated drift is left to the
#              readiness and merge gates rather than restarting the item's CI every pass (#204)
#   blocked    readiness found a real blocker (failed check, review thread, conflict, unknown
#              policy...), or a version constant's value is taken (#449): another open PR or the
#              base already has it, so merging the base in cannot clear it and a lane takes the
#              next value. Judged twice: `merge-sensitive.sh constants` on the worktree right before
#              each base merge (the merge would hide an equal bump from the diff; nothing is merged,
#              pushed or recorded without a PR; unverified is `waiting`), and pr-merge.sh's stale
#              refusal (exit 11 whose last `stale:` log line is `stale: PR N sets version constant`).
#              Parked until `retry`. GitHub's own update-branch merges are not covered
#   conflict | checkfail | error   parked until `retry`; `error` also when the item's known PR
#              is closed without merging (#590): nothing is fetched, pushed or opened for it again,
#              and `retry` finds it closed again; re-enqueue under a new id for a new PR
#   superseded a conflict that supersede-check.sh calls a SUPERSEDED-CANDIDATE (later merges ship
#              the PR's issue another way): taken off the queue front, parked until `retry`, for
#              an evidence session (roles/supersede-evidence.md), never a re-apply
#   held       the item's PR is in the hold file (hold.sh), or its latest internal review verdict
#              (review-ledger.sh) is not ship (also pr-merge.sh exit 14), or a release freeze is on
#              (freeze.sh: every PR is held until `freeze.sh end`), or its known PR carries the
#              superseded-candidate label (supersede-label.sh, #578: read with the PR's state, before
#              any fetch, base merge or check; pr-merge.sh exit 14 is the backstop for a PR
#              labelled later or not yet known), or pr-merge.sh attempted nothing
#              as a gate could not be verified (exit 9 and `unverified: ...; nothing was attempted`,
#              e.g. merge-sensitive.sh paths cannot judge a version bump, #575, or failed with nothing
#              printed, which pr-merge.sh names with its exit, #582: named, since it may
#              never clear by itself; a transient one clears on the next pass): set aside so
#              the rest of the queue runs, nothing pushed or merged for it. Every pass re-checks it
#              (a known PR before any fetch or push) and resumes it once `hold.sh release` (or
#              check --release) has cleared the hold, or a newer ship verdict is recorded; no
#              `retry` needed. A hold file or review ledger that cannot be read leaves it `waiting`.
#              A ship verdict recorded --head R holds the PR (`review:stale`) once its head moved
#              past R, unless only GitHub-made update-branch merges came after R (#210); the
#              queue's own base merge is made locally, so it needs a review of the new head
# Bot review (pr-merge.sh exit 13): the item asks `review-gate.sh request --pr N` once per pushed
# head; the gate's throttle decides whether a request is posted and never asks an out-of-quota bot.
# The answer is in the outcome detail: `review requested from <bot>`, `review throttled until
# <iso>` (later passes only drain that bot's queue, so the PR keeps its place), or `no review
# requested: the review bot is out of quota` (asked again next pass), or `waiting for an automatic
# review from <bot>` (no request phrase is set). <id>.review records it.
# The merge is never attempted for an item that is not READY on a fresh pr-ready.sh row for the
# exact pushed head, whatever the server's branch protection would allow; pr-merge.sh re-checks.
# Logs of the check and of errors are under <state dir>/merge-queue/logs/.
# Env: MERGE_QUEUE_CHECK_CMD   run in the worktree after the base merge (unset: no check; a
#                              direct-merge campaign should still set a cheap structural gate)
#      MERGE_QUEUE_ADMIN_EVIDENCE, MERGE_QUEUE_ADMIN_CHECKS (comma list)  a BLOCK row whose only
#                              blockers are failures of those checks goes to pr-merge.sh --admin
#                              --except-check ...; pr-merge.sh enforces the fast-path, authorization
#                              and every other gate
#      MERGE_QUEUE_UPDATE_BEHIND=always  merge every base move into a waiting item, protected or not.
#                              Only an override: a PR that pr-ready.sh reports BEHIND (strict
#                              branch protection, #251) gets the base merged in on the next pass
#                              without it; set it when the strict setting is unreadable (classic
#                              protection without admin rights reads as not strict)
#      ORCHESTRATE_UPDATE_CAP, _GAP, _HOST_GATE  pace the pushes of base merges (each starts CI)
#                              through update-pace.sh gate (#219): a paced item is `waiting
#                              (update paced ...)` and a later pass pushes it. Unset: no pacing
#      MERGE_QUEUE_MAIN_HEALTH_ARGS  extra main-health.sh flags (e.g. --ignore-workflow Badges)
#      ORCHESTRATE_DIRECT_MERGE=1    deliberate ungated mode (only on the user's word): no readiness
#                              gate here or in pr-merge.sh
# Exit (run-once): 0 pass finished (a red default branch no longer stops it: forward-fix.md)
# The worktree must be clean and on the branch. Never forces a push and never rewrites history.
set -euo pipefail
# This script's directory with no subshell or dirname process: every script start pays for it (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"
orch_gh_priority normal

case "${1:-}" in -h | --help) orch_usage; exit 0 ;; -*) echo "merge-queue.sh: unknown argument: $1" >&2; exit 2 ;; esac
cmd=${1:-}
if [[ -n "$cmd" ]]; then shift; fi

# parent_branch NAME-N -> the branch NAME-N stacks on. The parent of `-2` is the bare name.
parent_branch() {
  local b=$1
  if [[ "$b" =~ ^(.+)-([0-9]+)$ ]]; then
    local name=${BASH_REMATCH[1]} n=$((10#${BASH_REMATCH[2]}))
    if ((n == 2)); then echo "$name"; elif ((n > 2)); then echo "$name-$((n - 1))"; fi
  fi
}

if [[ "$cmd" == parent ]]; then
  parent_branch "${1:?parent needs a branch}"
  exit 0
fi

repo="" id="" worktree="" branch="" title="" body="" requires="-" arg=""
case "$cmd" in
  add | run-once | status | retry) ;;
  *) orch_usage >&2; exit 2 ;;
esac
while (($#)); do
  case "$1" in
    --repo) repo=$2; shift 2 ;;
    --id) id=$2; shift 2 ;;
    --worktree) worktree=$2; shift 2 ;;
    --branch) branch=$2; shift 2 ;;
    --title) title=$2; shift 2 ;;
    --body-file) body=$2; shift 2 ;;
    --requires) requires=$2; shift 2 ;;
    *)
      if [[ "$cmd" == retry && -z "$arg" && "$1" != -* ]]; then arg=$1; shift; continue; fi
      echo "merge-queue.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done
[[ "$cmd" != retry || -n "$arg" ]] || { echo "merge-queue.sh: retry needs an id" >&2; exit 2; }

repo=$(orch_repo "$repo")
qdir="$(orch_state_dir "$repo")/merge-queue"
mkdir -p "$qdir/logs"
queue="$qdir/queue.tsv"
touch "$queue"

# Builtin reads, no head or cat process: every queue row pays for them on every pass (#112).
outcome_of() {
  local l=""
  [[ -f "$qdir/$1.outcome" ]] || return 0
  IFS= read -r l <"$qdir/$1.outcome" || true
  [[ -z "$l" ]] || printf '%s\n' "$l"
}
# file_of F -> F's contents (trailing newlines dropped), nothing when F is missing or unreadable.
file_of() { [[ -f "$1" ]] && printf '%s\n' "$(<"$1")" 2>/dev/null || true; }
set_outcome() { printf '%s\n%s\n' "$2" "${3:-}" >"$qdir/$1.outcome"; echo "$1: $2${3:+ ($3)}"; }

# review_detail ID PR HEAD -> the outcome detail for a PR waiting on a bot review. Asks
# review-gate.sh once per head (a throttled ask only drains its bot's queue on later passes) and
# records "head<TAB>bot<TAB>state" in <id>.review (state: requested|throttled|waiting|quota|failed).
review_detail() {
  local rpr=$2 rhead=$3 rec="$qdir/$1.review" rlog="$qdir/logs/$1.log" phead="" pbot="" pstate="" line rrc=0
  local -a rargs
  if [[ -f "$rec" ]]; then
    IFS=$'\t' read -r phead pbot pstate <"$rec" || true
    [[ "$phead" == "$rhead" ]] || { pbot=""; pstate=""; }
  fi
  if [[ "$pstate" == requested ]]; then echo "review requested from $pbot"; return 0; fi
  if [[ "$pstate" == waiting ]]; then echo "waiting for an automatic review from $pbot"; return 0; fi
  if [[ "$pstate" == throttled ]]; then rargs=(--bot "$pbot"); else rargs=(--pr "$rpr"); fi
  line=$(orch_run review-gate.sh request --repo "$repo" "${rargs[@]}" 2>>"$rlog") || rrc=$?
  echo "review-gate.sh request ${rargs[*]}: ${line:-exit $rrc}" >>"$rlog"
  line=$(awk 'END { print }' <<<"$line")
  case "$line" in
    "requested "*)
      local got=${line#requested }; got=${got%% *}
      if [[ "$pstate" == throttled && "$line" != *" pr=$rpr "* ]]; then
        # The drain posted an older queued PR; this one keeps its place for the next window.
        printf '%s\t%s\tthrottled\n' "$rhead" "$got" >"$rec"
        echo "review queued for $got behind another PR"; return 0
      fi
      printf '%s\t%s\trequested\n' "$rhead" "$got" >"$rec"
      echo "review requested from $got" ;;
    "empty "*) # Queue drained elsewhere: the request for this PR was posted.
      printf '%s\t%s\trequested\n' "$rhead" "$pbot" >"$rec"
      echo "review requested from $pbot" ;;
    "throttled "*)
      local tbot=${line#throttled }; tbot=${tbot%% *}
      local next=${line#*next=}; next=${next%% *}
      printf '%s\t%s\tthrottled\n' "$rhead" "$tbot" >"$rec"
      echo "review throttled until $next ($tbot)" ;;
    "not-requested "*) # No request phrase is set: wait for an automatic review of this head.
      local wbot=${line#not-requested }; wbot=${wbot%% *}
      printf '%s\t%s\twaiting\n' "$rhead" "$wbot" >"$rec"
      echo "waiting for an automatic review from $wbot" ;;
    "out-of-quota "*)
      printf '%s\t-\tquota\n' "$rhead" >"$rec"
      echo "no review requested: the review bot is out of quota" ;;
    *)
      printf '%s\t%s\tfailed\n' "$rhead" "${pbot:--}" >"$rec"
      echo "review request failed (exit $rrc), see $rlog" ;;
  esac
}

# held_detail PR [HEAD] -> the outcome detail for an item whose PR the hold file holds (orch_hold_of).
# Returns 1 when PR is not held, 2 when the hold file could not be read. With HEAD, a ship verdict
# pinned to another head must cover it, judged in the item's worktree $qwt (#210).
held_detail() {
  local hrc=0 hold
  hold=$(orch_hold_of "$repo" "$1") || hrc=$?
  if ((hrc == 0)); then echo "PR $1 is held: $hold; $(orch_hold_hint "$hold")"; return 0; fi
  ((hrc == 1)) || return "$hrc"
  # The latest internal review verdict holds it too (#206).
  hrc=0
  hold=$(orch_review_hold_of "$repo" "$1" "${2:-}" "$base" "$qwt") || hrc=$?
  ((hrc == 0)) || return "$hrc"
  if [[ "$hold" == *" review:stale "* ]]; then
    echo "PR $1 is held by its review: $hold; review this head and record it (review-ledger.sh record --head)"; return 0
  fi
  echo "PR $1 is held by its review: $hold; a newer ship verdict (review-ledger.sh record) clears it"
}

# park_if_held ID PR [HEAD]: true (and the outcome written) when the item must not go on this pass.
park_if_held() {
  local hd hrc=0
  hd=$(held_detail "$2" "${3:-}") || hrc=$?
  case "$hrc" in
    0) set_outcome "$1" held "$hd" ;;
    1) return 1 ;;
    *) set_outcome "$1" waiting "hold file or review ledger unreadable; will re-check" ;;
  esac
}

# registry_only WORKTREE BASE LOG: true when merging origin/BASE into WORKTREE's HEAD conflicts only
# in registry files (#560): every conflicted path, read with `git merge-tree` (nothing written; its
# stderr goes to LOG, #576), matches a merge-sensitive pattern as registry-merge.sh matches it (a
# `dir/` prefix, else a bash glob where `*` also matches `/`). No pattern configured, or no
# conflicted path: false. Status 2, with those paths printed, when a conflicted registry file is
# also a generated file (a glob of regen-merge.sh's spec, ORCHESTRATE_GENERATED_FILES else
# <state dir>/generated-files.tsv, matched as regen-merge.sh matches it, #576): a row merge would
# skip its regeneration, so the item is parked instead.
registry_only() {
  local pats gens p path hit n=0 first=yes re both=""
  pats=$({ file_of "$(orch_state_dir "$repo")/merge-sensitive"; tr ',' '\n' <<<"${ORCHESTRATE_MERGE_SENSITIVE:-}"; } |
    sed -e 's/#.*//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' | awk 'NF && !seen[$0]++')
  [[ -n "$pats" ]] || return 1
  gens=$(awk -F'\t' '$1 != "" && $1 !~ /^#/ && $2 != "" { print $1 }' \
    "${ORCHESTRATE_GENERATED_FILES:-$(orch_state_dir "$repo")/generated-files.tsv}" 2>/dev/null || true)
  while IFS= read -r -d '' path; do
    if [[ "$first" == yes ]]; then first=no; continue; fi # the merged tree's id comes first
    hit=no
    while IFS= read -r p; do
      # shellcheck disable=SC2053  # the pattern is a glob on purpose
      if [[ "$p" == */ ]]; then [[ "$path" != "$p"* ]] || hit=yes; elif [[ "$path" == $p ]]; then hit=yes; fi
    done <<<"$pats"
    [[ "$hit" == yes ]] || return 1
    while IFS= read -r p; do
      re=$(printf '%s' "$p" | sed -e 's/[.+^$(){}|\\]/\\&/g' -e 's/\*\*/@DS@/g' -e 's/\*/[^\/]*/g' -e 's/?/[^\/]/g' -e 's/@DS@/.*/g')
      if [[ -n "$p" && "$path" =~ ^${re}$ ]]; then both+="${both:+ }$path"; break; fi
    done <<<"$gens"
    n=$((n + 1))
  done < <(git -C "$1" merge-tree --write-tree --name-only --no-messages -z HEAD "origin/$2" 2>>"$3" || true)
  if [[ -n "$both" ]]; then echo "$both"; return 2; fi
  ((n > 0))
}

# unmet_deps REQUIRES -> the ids in the list whose outcome is not `merged`.
unmet_deps() {
  local dep missing=() deps
  [[ "$1" == "-" || -z "$1" ]] && return 0
  IFS=, read -r -a deps <<<"$1"
  for dep in "${deps[@]}"; do
    [[ "$(outcome_of "$dep")" == merged ]] || missing+=("$dep")
  done
  ((${#missing[@]})) && (IFS=,; echo "${missing[*]}")
  return 0
}

case "$cmd" in
  add)
    [[ "$id" =~ ^[A-Za-z0-9._-]+$ && -n "$worktree" && -n "$branch" && -n "$title" && -n "$body" ]] ||
      { orch_usage >&2; exit 2; }
    if grep -Fxq -- "$id" < <(cut -f1 "$queue"); then
      echo "refused: id '$id' is already queued; ids are never reused" >&2; exit 3
    fi
    if [[ "$requires" == auto ]]; then
      p=$(parent_branch "$branch")
      requires=$(awk -F'\t' -v p="$p" '$3 == p {print $1; exit}' "$queue")
      [[ -n "$p" && -n "$requires" ]] || { echo "refused: no queued parent for $branch" >&2; exit 3; }
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$id" "$worktree" "$branch" "$title" "$body" "$requires" >>"$queue"
    echo "queued $id (requires $requires)"
    ;;
  status)
    while IFS=$'\t' read -r qid _ qbranch _ _ qreq; do
      out=$(outcome_of "$qid")
      if [[ -z "$out" ]]; then
        miss=$(unmet_deps "$qreq")
        out=${miss:+blocked:$miss}; out=${out:-pending}
      fi
      printf '%s\t%s\t%s\n' "$qid" "$out" "$qbranch"
    done <"$queue"
    ;;
  retry)
    out=$(outcome_of "$arg")
    case "$out" in
      merged) echo "refused: $arg is already merged" >&2; exit 3 ;;
      "") echo "$arg has no outcome; nothing to retry" ;;
      *) rm -f "$qdir/$arg.outcome"; echo "$arg re-armed (was $out)" ;;
    esac
    ;;
  run-once)
    base=$(orch_default_branch "$repo")
    if [[ "${ORCHESTRATE_DIRECT_MERGE:-0}" != 1 ]]; then
      # Fresh main evidence for this pass, reported only: red writes MAIN_RED (information for the
      # one fix lane), unknown leaves it as it was; neither holds an item (forward-fix.md).
      read -r -a mh_args <<<"${MERGE_QUEUE_MAIN_HEALTH_ARGS:-}"
      mh=$(orch_run main-health.sh --repo "$repo" --branch "$base" ${mh_args[@]+"${mh_args[@]}"} 2>&1) || true
      echo "main: $mh"
    fi
    pushes=0
    while IFS=$'\t' read -r -u 3 qid qwt qbranch qtitle qbody qreq; do
      prev=$(outcome_of "$qid")
      [[ -z "$prev" || "$prev" == waiting || "$prev" == held ]] || continue
      miss=$(unmet_deps "$qreq")
      if [[ -n "$miss" ]]; then echo "$qid: blocked on $miss"; continue; fi
      log="$qdir/logs/$qid.log"
      [[ "$prev" == waiting || "$prev" == held ]] || : >"$log"
      if [[ -n "$(git -C "$qwt" status --porcelain)" ]] ||
        [[ "$(git -C "$qwt" branch --show-current)" != "$qbranch" ]]; then
        set_outcome "$qid" error "worktree dirty or not on $qbranch"; continue
      fi
      # The PR this item already has, if any, is inspected first (merged included), so a pass after
      # a lost response or a retry never pushes, opens or merges a second time.
      if [[ -f "$qdir/$qid.pr" ]]; then
        known=$(<"$qdir/$qid.pr")
        if ! kstate=$(orch_read_retry 3 gh pr view "$known" --repo "$repo" --json state,labels |
          jq -re '.state + (if [.labels[]?.name] | index("superseded-candidate") then " superseded" else "" end)'); then
          set_outcome "$qid" waiting "PR $known unreadable (transient); will re-check"; continue
        fi
        if [[ "$kstate" == MERGED* ]]; then set_outcome "$qid" merged "PR $known (confirmed on re-check)"; continue; fi
        # Closed without merging (#590): the owner's answer, final. Nothing is fetched, pushed or
        # opened again (a new PR would reopen the work the owner closed); `retry` reads it again.
        if [[ "$kstate" == CLOSED* ]]; then
          cwhy=""; [[ "$kstate" != *" superseded" ]] || cwhy=" as a duplicate (superseded-candidate)"
          set_outcome "$qid" error "PR $known closed without merging$cwhy; re-enqueue under a new id to open a new one"; continue
        fi
        # A duplicate open PR (supersede-label.sh, #578) is held before any fetch, base merge or
        # check; pr-merge.sh's exit 14 stays the backstop for a PR labelled since this read. Only an
        # open one: the owner closing it is the answer, and its stale label must not hold it forever.
        if [[ "$kstate" == "OPEN superseded" ]]; then
          set_outcome "$qid" held "PR $known carries the superseded-candidate label (a newer open PR duplicates it; supersede-label.sh report); closing one of the pair, or removing the label, clears it"; continue
        fi
        # The head this queue last pushed stands for the PR's head here (#210).
        if park_if_held "$qid" "$known" "$(file_of "$qdir/$qid.pushed" 2>/dev/null)"; then continue; fi
      fi
      orch_git_net -C "$qwt" fetch -q origin >>"$log" 2>&1 || { set_outcome "$qid" error "fetch failed, see $log"; continue; }
      # Resuming a waiting item: the base merge, check and push are already done when the pushed
      # head is unchanged and either still contains the current base, or the base moved only
      # outside the protected paths (merge-sensitive.sh drift, #204): re-validating the front on
      # unrelated drift restarts its CI on every merge to main and starves it. A stale refusal or a
      # BEHIND row under strict protection (<id>.refresh, #251) or MERGE_QUEUE_UPDATE_BEHIND=always
      # merges any drift in.
      local_head=$(git -C "$qwt" rev-parse HEAD)
      resume=""
      if [[ ( "$prev" == waiting || "$prev" == held ) && "$(file_of "$qdir/$qid.pushed" 2>/dev/null)" == "$local_head" ]] &&
        [[ "$(git -C "$qwt" rev-parse -q --verify "origin/$qbranch" || true)" == "$local_head" ]]; then
        if git -C "$qwt" merge-base --is-ancestor "origin/$base" HEAD; then
          resume="resuming at ${local_head:0:9}"
        elif [[ "${MERGE_QUEUE_UPDATE_BEHIND:-protected}" != always && ! -f "$qdir/$qid.refresh" ]]; then
          drc=0
          dhits=$(orch_run merge-sensitive.sh drift --repo "$repo" --worktree "$qwt" --base "$base" 2>>"$log") || drc=$?
          if ((drc == 0)) && [[ -z "$dhits" ]]; then
            resume="resuming at ${local_head:0:9}: $base moved, but over no protected path"
          else
            if ((drc == 0)); then dhits=$(paste -sd, - <<<"$dhits"); else dhits="paths (drift unverified)"; fi
            echo "$qid: $base moved over protected $dhits; merging it in" >>"$log"
          fi
        fi
      fi
      if [[ -n "$resume" ]]; then
        echo "$qid: $resume" >>"$log"
      else
        # A version constant the base or an earlier open PR already took (#449), judged before the
        # base merge: git merges two equal bumps cleanly, and the diff would no longer show it.
        # Only where the repo configures constants (the state dir's version-constants file).
        if [[ -f "$(orch_state_dir "$repo")/version-constants" ]]; then
          vargs=(constants --repo "$repo" --worktree "$qwt" --base "$base")
          [[ ! -f "$qdir/$qid.pr" ]] || vargs+=(--pr "$(<"$qdir/$qid.pr")")
          vrc=0
          vout=$(orch_run merge-sensitive.sh "${vargs[@]}" 2>>"$log") || vrc=$?
          echo "$qid: $vout" >>"$log"
          if ((vrc == 3)); then set_outcome "$qid" blocked "$vout"; continue; fi
          if ((vrc == 9)); then set_outcome "$qid" waiting "version constants $vout; will re-check"; continue; fi
          if ((vrc != 0)); then set_outcome "$qid" error "merge-sensitive.sh constants exit $vrc, see $log"; continue; fi
        fi
        # Every push starts CI: paced by update-pace.sh (cap per pass, gap, host load; #219). Off
        # unless configured; a pacing script that fails does not hold the queue.
        prc=0
        pace=$(orch_run update-pace.sh gate --repo "$repo" --done "$pushes" 2>>"$log") || prc=$?
        if ((prc == 3)); then set_outcome "$qid" waiting "update paced (${pace#wait }); a later pass pushes it"; continue; fi
        # Merge the base right before the push; generated-file conflicts are regenerated.
        mrc=0
        orch_run regen-merge.sh --worktree "$qwt" --base "$base" >>"$log" 2>&1 || mrc=$?
        # A conflict only in registry files goes to registry-merge.sh (#560; order: the header).
        rwhy="" rgc=1
        if ((mrc == 3)); then rgc=0; rgen=$(registry_only "$qwt" "$base" "$log") || rgc=$?; fi
        # A registry file that is also generated is never row-merged: it needs regenerating (#576).
        ((rgc != 2)) || rwhy="$rgen: a registry file and a generated file, not row-merged without regenerating; "
        if ((rgc == 0)); then
          mrc=0
          rout=$(orch_run registry-merge.sh --repo "$repo" --worktree "$qwt" --base "$base" 2>&1) || mrc=$?
          printf '%s\n' "$rout" >>"$log"
          rwhy="registry-merge exit $mrc: $(awk 'END { print }' <<<"$rout"); "
          case "$mrc" in 0) ;; 3 | 4 | 5 | 6) mrc=3 ;; *) set_outcome "$qid" error "${rwhy}see $log"; continue ;; esac
        fi
        case "$mrc" in
          0) ;;
          3) # Superseded by later merges? Then it needs an evidence session, not a conflict lane.
            sargs=(--repo "$repo" --worktree "$qwt" --base "$base")
            [[ ! -f "$qdir/$qid.pr" ]] || sargs+=(--pr "$(<"$qdir/$qid.pr")")
            src=0; orch_run supersede-check.sh "${sargs[@]}" >>"$log" 2>&1 || src=$?
            if ((src == 10)); then set_outcome "$qid" superseded "route to an evidence session, see $log"; continue; fi
            set_outcome "$qid" conflict "${rwhy}see $log"; continue ;;
          5) set_outcome "$qid" conflict "generated files did not regenerate cleanly, see $log"; continue ;;
          *) set_outcome "$qid" error "base merge failed, see $log"; continue ;;
        esac
        if [[ -n "${MERGE_QUEUE_CHECK_CMD:-}" ]] &&
          ! (cd "$qwt" && bash -c "$MERGE_QUEUE_CHECK_CMD") >>"$log" 2>&1; then
          set_outcome "$qid" checkfail "see $log"; continue
        fi
        orch_git_net -C "$qwt" push -q origin "$qbranch" >>"$log" 2>&1 || { set_outcome "$qid" error "push rejected, see $log"; continue; }
        local_head=$(git -C "$qwt" rev-parse HEAD)
        printf '%s\n' "$local_head" >"$qdir/$qid.pushed"
        rm -f "$qdir/$qid.refresh"
        pushes=$((pushes + 1))
        rargs=(--repo "$repo" --source merge-queue)
        [[ ! -f "$qdir/$qid.pr" ]] || rargs+=(--pr "$(<"$qdir/$qid.pr")")
        orch_run update-pace.sh record "${rargs[@]}" >>"$log" 2>&1 || true
      fi
      list_open() { orch_read_retry 3 gh pr list --repo "$repo" --head "$qbranch" --state open --limit 100 --json number,headRefOid; }
      # first_open: the list's length, then its first PR's number and head, from one jq (#112).
      first_open() {
        IFS=$'\x1f' read -r nprs pr head <<<"$(jq -r '(try .[0] catch null) as $f
          | [length, ($f.number // ""), ($f.headRefOid // "")] | map(tostring) | join("\u001f")' <<<"$prs")"
      }
      if ! prs=$(list_open); then set_outcome "$qid" waiting "PR lookup failed (transient)"; continue; fi
      first_open
      if [[ "$nprs" == 0 ]]; then
        # Already merged at this exact head (an earlier pass lost the answer)? Then it is done.
        if ! merged=$(orch_read_retry 3 gh pr list --repo "$repo" --head "$qbranch" --state merged --limit 100 --json number,headRefOid); then
          set_outcome "$qid" waiting "PR lookup failed (transient)"; continue
        fi
        mpr=$(jq -r --arg h "$local_head" '[.[] | select(.headRefOid == $h)][0].number // empty' <<<"$merged")
        if [[ -n "$mpr" ]]; then
          printf '%s\n' "$mpr" >"$qdir/$qid.pr"
          set_outcome "$qid" merged "PR $mpr (already merged at ${local_head:0:9})"; continue
        fi
        # A create whose response was lost may still have opened the PR: look before reporting.
        gh pr create --repo "$repo" --head "$qbranch" --base "$base" --title "$qtitle" --body-file "$qbody" >>"$log" 2>&1 ||
          echo "pr create failed; checking whether it was created anyway" >>"$log"
        if ! prs=$(list_open); then set_outcome "$qid" waiting "PR lookup after create failed (transient)"; continue; fi
        first_open
        [[ "$nprs" != 0 ]] || { set_outcome "$qid" error "pr create failed, see $log"; continue; }
      fi
      [[ -z "$pr" ]] || printf '%s\n' "$pr" >"$qdir/$qid.pr"
      [[ -n "$pr" && -n "$head" ]] || { set_outcome "$qid" error "no open PR for $qbranch"; continue; }
      if park_if_held "$qid" "$pr" "$head"; then continue; fi
      if [[ "$head" != "$local_head" ]]; then
        set_outcome "$qid" waiting "PR $pr shows head ${head:0:9}, pushed ${local_head:0:9}"; continue
      fi
      margs=(--repo "$repo" --pr "$pr" --head "$head")
      if [[ "${ORCHESTRATE_DIRECT_MERGE:-0}" != 1 ]]; then
        row=$(ORCHESTRATE_GIT_DIR=$qwt orch_run pr-ready.sh --repo "$repo" --base "$base" --pr "$pr" 2>>"$log" | awk 'NR == 1') || row=""
        IFS=$'\t' read -r _ verdict rhead _ _ detail <<<"$row"
        if [[ -z "$row" ]]; then set_outcome "$qid" error "no readiness row for PR $pr"; continue; fi
        if [[ "$head" != "$rhead"* ]]; then set_outcome "$qid" waiting "readiness row is for $rhead"; continue; fi
        # Not there yet (pending, unreported, unknown mergeability) is waiting; anything else blocks.
        # Behind under strict protection (#251): the next pass merges the base in (<id>.refresh).
        others=""; fails=""; behind=no
        for token in $detail; do
          case "$token" in
            pending:* | few-checks=0 | mergeable=UNKNOWN | -) ;;
            behind) behind=yes ;;
            fail:*) fails+=",${token#fail:}" ;;
            *) others+=" $token" ;;
          esac
        done
        if [[ "$behind" == yes && ( "$verdict" == BEHIND || "$verdict" == WAIT || -z "$others" ) ]]; then
          : >"$qdir/$qid.refresh"
          set_outcome "$qid" waiting "PR $pr: $detail; $base requires up-to-date branches, next pass merges it in"; continue
        fi
        case "$verdict" in
          READY) ;;
          WAIT) set_outcome "$qid" waiting "PR $pr: $detail"; continue ;;
          BLOCK)
            if [[ -z "$others" && -z "$fails" ]]; then set_outcome "$qid" waiting "PR $pr: $detail"; continue; fi
            if [[ -z "$others" && -n "${MERGE_QUEUE_ADMIN_EVIDENCE:-}" && -n "${MERGE_QUEUE_ADMIN_CHECKS:-}" ]]; then
              margs+=(--admin --evidence "$MERGE_QUEUE_ADMIN_EVIDENCE")
              IFS=, read -r -a admin_checks <<<"$MERGE_QUEUE_ADMIN_CHECKS"
              for c in "${admin_checks[@]}"; do margs+=(--except-check "$c"); done
            else
              set_outcome "$qid" blocked "PR $pr: $detail"; continue
            fi ;;
          *) set_outcome "$qid" blocked "PR $pr: $verdict $detail"; continue ;;
        esac
      fi
      rc=0 lsz=0
      [[ ! -f "$log" ]] || lsz=$(wc -c <"$log")
      ORCHESTRATE_GIT_DIR=$qwt orch_run pr-merge.sh "${margs[@]}" >>"$log" 2>&1 || rc=$?
      case "$rc" in
        0) set_outcome "$qid" merged "PR $pr" ;;
        6) set_outcome "$qid" blocked "admin merge refused, see $log" ;;
        7) set_outcome "$qid" waiting "pr-merge found it not ready, see $log" ;;
        8) set_outcome "$qid" waiting "merge queued on GitHub; will confirm" ;;
        9) # A gate pr-merge.sh could not verify (`...; nothing was attempted`, this run's output only)
          # is no unknown merge: held under its own reason, which may never clear by itself (#575).
          uv=$(tail -c +"$((lsz + 1))" "$log" | grep '^unverified: .*; nothing was attempted$' | tail -n 1 || true)
          if [[ -n "$uv" ]]; then set_outcome "$qid" held "PR $pr not merged, ${uv%; nothing was attempted}; pr-merge.sh attempted nothing, every pass re-checks it"; continue; fi
          set_outcome "$qid" waiting "merge outcome unknown; will reconcile" ;;
        11) # A version constant another PR or the base already took: a base merge cannot change it.
          # Only pr-merge.sh's last `stale:` line (a warning may follow it): the log keeps earlier passes' lines.
          cst=$(grep '^stale: ' "$log" | tail -n 1 | grep '^stale: PR [0-9]* sets version constant' || true)
          if [[ -n "$cst" ]]; then set_outcome "$qid" blocked "PR $pr: ${cst#stale: }"; continue; fi
          : >"$qdir/$qid.refresh"; set_outcome "$qid" waiting "base moved past a merge-sensitive path; next pass merges it in again" ;;
        12) set_outcome "$qid" waiting "another merge holds a merge-sensitive path lock" ;;
        15) set_outcome "$qid" blocked "PR $pr's base branch is finished; retarget the PR as pr-merge.sh's message says (gh pr edit $pr --base <branch>), see $log" ;;
        14) set_outcome "$qid" held "$(held_detail "$pr" "$head" || echo "pr-merge refused PR $pr as held, see $log")" ;;
        13) set_outcome "$qid" waiting "waiting for a bot review (review-gate.sh policy): $(review_detail "$qid" "$pr" "$head")" ;;
        10) set_outcome "$qid" waiting "merge pending on GitHub (5xx, in progress or outage); will reconcile"
          if [[ -f "$(orch_state_dir "$repo")/GITHUB_OUTAGE" ]]; then echo "paused: GitHub outage; pass stopped"; break; fi ;;
        *) set_outcome "$qid" error "pr-merge exit $rc, see $log" ;;
      esac
    done 3<"$queue"
    ;;
esac
