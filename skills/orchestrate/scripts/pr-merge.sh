#!/usr/bin/env bash
# Merge ONE pull request after re-checking, at merge time, that it is still the PR that was judged
# ready. Never merges a draft, a fork-head PR, a PR by an unlisted author, or a moved head.
#
# Usage: pr-merge.sh --pr N --head SHA [--repo OWNER/REPO] [--author LOGIN]...
#                    [--method squash|merge|rebase] [--main-fix]
#                    [--admin --except-check NAME... --evidence TEXT] [--ignore-check NAME]...
#                    [--advisory-file]
#                    [--worktree DIR --merge-check CMD] [--route-red [--classifier CMD]]
#   --head      the head SHA (any prefix >= 7) that pr-ready.sh judged; a moved head refuses
#   --admin     bypass branch protection. Allowed only in the fast path: more open PRs than
#               ORCHESTRATE_FAST_PATH_OVER (default 20), or ORCHESTRATE_ADMIN_MERGE=1 when the
#               user authorized it. Needs --evidence naming the classified flake or pending
#               advisory check being bypassed; it is written to the merge log. The exception is
#               only for the checks named by --except-check: a fresh pr-ready.sh row for this PR
#               must show no blocker other than failures of exactly those checks (no review
#               thread, unknown thread or policy read, conflict, pending check, missing required
#               check), or the merge is refused with exit 6.
#   --ignore-check  advisory checks, passed to pr-ready.sh for that row. If one of them is failing
#               on the head, --evidence is required too (and logged), as in direct mode. Outside
#               direct mode the same holds when one is pending or required but missing, or the
#               head's checks cannot be read as passing (#428).
#   --advisory-file  add the names in <state dir>/advisory-checks as --ignore-check (#412)
#   --route-red  for a per-PR merge loop (#666): a fresh row that is red with nothing pending (BLOCK
#               with fail:, no pending: and no conflict), on a head the latest review-ledger.sh
#               verdict covers as a ship (pinned to this head, or orch_review_covers), is routed
#               instead of refused with exit 7; with no such ship it stays exit 7, so a red PR
#               nobody reviewed is never recorded as reviewed.
#               Each failing check's log is read (job-log.sh --pr N --check C), classified with
#               --classifier CMD (else ORCHESTRATE_CLASSIFIER_CMD; run as `CMD --repo R --run ID`,
#               first word of its first line; none: unknown) and judged by failure-triage.sh decide.
#               A check whose job is running again (job-log.sh exit 10) counts as pending: exit 7.
#               Every check `rerun` or `rerun-full` there: each workflow run is re-run once
#               (failure-triage.sh rerun, --full when any of its checks needs it; refused a second
#               time on the same head), the run's other checks are logged to pr-reruns.tsv as re-run
#               with it, and the exit is 17; keep polling.
#               Anything else (a second failure on the head, a failure the classifier placed, no
#               domain, a refused rerun): the PR goes to repair, nothing is re-run, and the exit is
#               16. Repair is the shepherd's: a fix-first verdict for this head is recorded
#               (review-ledger.sh record --note `red: <check>: <decide line>; ...`), which holds the
#               PR (exit 14 from then on) and makes the next `shepherd.sh pass` print `hold` or
#               `repair engine:<e>` (roles/pr-shepherd.md). A check whose log can never
#               be read (job-log.sh exit 12 expired, 13 forbidden, 15 no Actions run, such as a
#               third-party status) goes to repair too, `red: <check>: <why>`, nothing re-run (#734).
#               A log not available yet (exit 11, 14), a failed log read, a head that moved before the
#               verdict is written, or a read or write that fails: exit 9 (`unverified: ...`, nothing recorded), so the next poll
#               tries again. Without --route-red such a row is exit 7.
#               A loop: 0 merged, 16 stop (repair owns it), 17 and 7 poll again, 14 stop (held).
# Without --admin the same fresh row must be READY for this exact head, or the merge is refused
# with exit 7 (the row's verdict and reasons are printed), so the merge never depends on the
# server's branch protection. Ungated merging is a deliberate mode: ORCHESTRATE_DIRECT_MERGE=1,
# set only on the user's word, skips this readiness gate (not the identity, head or hold checks).
#   --main-fix  accepted and ignored (compatibility): a red default branch (MAIN_RED) never refuses a
#               merge (forward-fix.md); the PR's own checks and review are the gate
# Merge-sensitive paths (merge-sensitive.sh; none configured: no reads, no effect): a PR touching
# one takes a per-pattern lock in <state dir>/locks/ for the merge, so merges over the same path are
# serialized (another PR holding it: exit 12; a lock older than ORCHESTRATE_SENSITIVE_LOCK_TTL,
# default 900 s, is taken over). Taking, judging, breaking and releasing these locks happen only
# under a kernel flock on <state dir>/sensitive.flock (fd 7, closed for children; waited for up to
# ORCHESTRATE_SENSITIVE_LOCK_WAIT s, default 10, then exit 12), so a lock is never seen half
# written by a new run and two runs never both break one expired lock (#525). A lock with no
# readable at (its writer was killed, or an older copy is writing it) is busy until the directory
# itself is older than the TTL. Then its head must contain the current base branch, or the
# merge-result check must pass (`--worktree DIR --merge-check CMD`: CMD runs on the base merged with
# the head in a temporary worktree of DIR); otherwise it is refused with exit 11 (merge the base in
# and wait for a green run). After exit 8, 9 or 10 the lock is kept, so a merge still in flight on
# GitHub keeps other PRs over that path waiting; a rerun for the same PR takes it back.
# The merge itself is bound to the full head SHA read here (gh pr merge --match-head-commit), so a
# push that lands between this check and the merge makes GitHub refuse it; that refusal is
# re-read and reported as a moved head, never retried without the guard.
# Every attempt is journaled before the mutation (<state dir>/ops/merge-pr<N>.json: repo, PR, full
# head, attempt id, state) and reconciled after it with bounded reads, keeping the merge command's
# exit code and full output in <state dir>/ops/. A rerun first reconciles an unfinished journal
# against the PR: already MERGED is reported as merged without merging again.
# Exit: 0 merged | 3 ineligible or head moved (also during the merge) | 4 unused (was: default
#       branch red; a red main no longer stops merging, forward-fix.md) | 5 merge rejected
#       | 6 --admin not allowed | 7 not ready | 8 accepted but queued on GitHub (merge queue or
#       auto-merge): not merged yet, do not merge again
#       | 9 outcome unknown (the PR could not be read back): run again later to reconcile; or a
#       gate could not be verified, one `unverified: ...; nothing was attempted` line (a
#       merge-sensitive.sh failure that printed nothing is named with its exit, #582)
#       | 10 pending on GitHub: the merge got a 5xx or "merge already in progress" and the PR is
#       still OPEN after the waits (`pending:`), or Pull Requests is in an outage (`outage:`);
#       not merged, not failed: do not merge by other means, run again later to reconcile
#       | 11 stale: touches a merge-sensitive path and the base moved past the head
#       | 12 busy: another PR's merge holds the lock of a merge-sensitive path it touches
#       | 13 needs review: the owner's bot-review policy (review-gate.sh check) is not met
#       | 14 held: the PR is in the hold file (hold.sh); only `hold.sh release` (or check
#       --release) clears it. Also every PR while a release freeze is on (freeze.sh; `freeze.sh
#       end` lifts it). Checked before the gates and again right before the merge.
#       Also when the PR's latest internal review verdict (review-ledger.sh) is not ship
#       (`held: ... latest internal review`); only a newer ship verdict clears that. A ship
#       recorded --head R holds a PR whose head moved past R, unless every commit after R that is
#       not on the base is a GitHub-made update-branch merge (orch_review_covers in _lib.sh, #210;
#       local git in ORCHESTRATE_GIT_DIR, default the current directory)
#       Also a PR carrying the superseded-candidate label (supersede-label.sh, #556: a newer open
#       PR duplicates it), read from the PR view already made here, in every mode; the owner
#       closing one of the pair, or removing the label, clears it
#       | 15 stacked base finished: the PR's base is not the default branch and that base's own PR
#       already merged or closed, or the branch is gone (#410): merging would strand the PR's
#       changes off the default branch. The message gives `gh pr edit N --base <the base PR's own base>`; retarget
#       first. Checked in every mode, after the hold check. An open base PR does not refuse.
#       | 16 red, handed to repair (--route-red only): a fix-first verdict was recorded for the head
#       | 17 red, every failing check re-run once as a flake (--route-red only): poll again
# Holds: a PR in <state dir>/holds, or whose latest review-ledger.sh verdict is fix-first, rethink,
# fixing, repairing or repaired (#212), is never merged, in any mode (--admin and
# ORCHESTRATE_DIRECT_MERGE included); a hold file or review ledger that cannot be read refuses
# with exit 9.
# Review policy: when <state dir>/review-policy is set and not off, review-gate.sh check must say
# ok for the head; a merge it allowed without a review is added to the unreviewed-merges ledger.
# GitHub outages: success is read from the PR state, never from the merge's exit code. A 5xx or
# "merge already in progress" is pending, not success or failure: githubstatus.com is read
# (gh-status.sh) and its non-operational components logged; then the PR state is re-read after
# waits of 60 s, 120 s, ... (ORCHESTRATE_MERGE_TRIES rounds, default 3; ORCHESTRATE_MERGE_BACKOFF
# never below 60). Only a 5xx is re-sent (still bound to the head); "already in progress" is only
# re-read. While Pull Requests is down it stops at once and writes <state dir>/GITHUB_OUTAGE; while
# that file exists every run re-reads the status first and pauses (exit 10, nothing attempted or
# logged) until Pull Requests is operational again.
# Without GraphQL (#266): Claude Code cloud sessions refuse GraphQL (`gh pr view`, `gh pr merge`,
# `gh pr list`) with HTTP 403. ORCHESTRATE_GH_API=rest, a refusal remembered on this state root, or
# one met now (orch_gh_api / orch_gh_refused in _lib.sh; auto, the default, tries GraphQL first)
# moves every read to REST (gh-rest-pr.sh view, gh-rest-pr.sh list for the --admin count) and the
# merge to `gh api -X PUT repos/R/pulls/N/merge -f merge_method=M -f sha=<full head>`. The sha binds
# the merge to the judged head as --match-head-commit does: GitHub answers a moved head with 409, a
# PR it will not merge with 405; both are read back like any refusal (exit 3 when the head moved,
# else exit 5). A 5xx is pending and journaled as above. Every guard and exit code is the same;
# --admin sends nothing extra (the PUT merges directly; bypassing protection is the token's right).
# The journal and the merges.log line say api=rest.
# Appends one line per attempt to <state dir>/merges.log.
set -euo pipefail
# This script's directory with no subshell or dirname process: every script start pays for it (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"
orch_gh_priority high

repo="" pr="" head="" method=squash admin=no evidence="" mwt="" mcheck=""
authors=() excepts=() ignores=() advisory=no route_red=no classifier=${ORCHESTRATE_CLASSIFIER_CMD:-}
while (($#)); do
  case "$1" in
    --repo) repo=$2; shift 2 ;;
    --pr) pr=$2; shift 2 ;;
    --head) head=$2; shift 2 ;;
    --author) authors+=("$2"); shift 2 ;;
    --method) method=$2; shift 2 ;;
    --admin) admin=yes; shift ;;
    --evidence) evidence=$2; shift 2 ;;
    --except-check) excepts+=("$2"); shift 2 ;;
    --ignore-check) ignores+=("$2"); shift 2 ;;
    --advisory-file) advisory=yes; shift ;;
    --main-fix) shift ;; # no-op since forward-fix.md: MAIN_RED stops nothing
    --worktree) mwt=$2; shift 2 ;;
    --merge-check) mcheck=$2; shift 2 ;;
    --route-red) route_red=yes; shift ;;
    --classifier) classifier=$2; shift 2 ;;
    -h | --help) orch_usage; exit 0 ;;
    *) echo "pr-merge.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done
[[ -n "$pr" && ${#head} -ge 7 ]] || { orch_usage >&2; exit 2; }
[[ -z "$mwt" && -z "$mcheck" || -n "$mwt" && -n "$mcheck" ]] ||
  { echo "pr-merge.sh: --worktree and --merge-check go together" >&2; exit 2; }
case "$method" in squash | merge | rebase) ;; *) echo "pr-merge.sh: bad --method $method" >&2; exit 2 ;; esac
api=$(orch_gh_api pr-merge.sh) || exit 2
repo=$(orch_repo "$repo")
((${#authors[@]})) || authors=("$(orch_author)")
state=$(orch_state_dir "$repo")
# --advisory-file: the names in <state dir>/advisory-checks (#412) count as --ignore-check, with
# its rule: a failing one needs --evidence (the probe below reads the raw state).
if [[ "$advisory" == yes ]]; then
  while IFS= read -r c; do [[ -z "$c" ]] || ignores+=("$c"); done < <(orch_advisory_checks "$repo")
fi
log() { printf '%s\tpr=%s\thead=%s\t%s\n' "$(orch_iso "$(orch_now)")" "$pr" "${head:0:9}" "$*" >>"$state/merges.log"; }

# gql_read ARGS...: a bounded GraphQL read (gh-read.sh) into $got. Returns 0 on success; 1 when
# it failed for another reason; 2 when GitHub refused GraphQL (then api=rest from here on).
gql_read() {
  local rc=0
  got=$(orch_gql_read 3 gh "$@") || rc=$?
  if ((rc == 2)); then got=""; api=rest; fi
  return "$rc"
}
# pr_view FIELDS: the PR as `gh pr view --json FIELDS` gives it, into $got (bounded reads). Over
# REST it is gh-rest-pr.sh view, which carries every field read here.
pr_view() {
  if [[ "$api" != rest ]]; then
    local grc=0
    gql_read pr view "$pr" --repo "$repo" --json "$1" || grc=$?
    ((grc != 0)) || return 0
    ((grc == 2)) || return 1
  fi
  got=$(orch_rest_pr view --repo "$repo" --pr "$pr" --tries 3)
}

# Merge-sensitive locks owned by this PR are released on exit, except while the merge may still be
# in flight on GitHub (8 queued, 9 unknown, 10 pending).
lockdir="$state/locks"
# The guard (#525): a kernel flock on $sflock, held on fd 7 (fd 9 and 8 belong to hold.sh,
# lane-claim.sh, shared-build.sh, main-sync.sh and _slots.sh) only while a run takes, judges, breaks
# or releases locks; never across the check or the merge. The kernel drops it when the run dies.
# Every child run while it is held closes fd 7 (7>&-); values come from builtins where possible.
sflock="$state/sensitive.flock" guarded=no
sens_flock_try() { perl -MFcntl=:flock -e 'open(my $f, ">&=", 7) or exit 2; flock($f, LOCK_EX|LOCK_NB) or exit 1'; }
# sens_guard: take the flock, polling every 0.1 s for up to ORCHESTRATE_SENSITIVE_LOCK_WAIT s.
# 0 held (or already held), 1 not taken.
sens_guard() {
  [[ "$guarded" == no ]] || return 0
  local i=0 rc max=$((${ORCHESTRATE_SENSITIVE_LOCK_WAIT:-10} * 10))
  { exec 7>>"$sflock"; } 2>/dev/null || return 1
  while :; do
    rc=0; sens_flock_try || rc=$?
    ((rc != 0)) || { guarded=yes; return 0; }
    ((rc == 1 && i < max)) || break
    i=$((i + 1)); sleep 0.1 7>&-
  done
  exec 7>&-
  return 1
}
sens_unguard() { [[ "$guarded" == no ]] || { exec 7>&-; guarded=no; }; }
release_locks() {
  local d o
  for d in "$lockdir"/sensitive-*; do
    [[ -d "$d" ]] || continue
    # Under the guard, so the dir judged is the dir removed (no break or retake in between).
    sens_guard || { echo "warning: could not take $sflock; merge-sensitive locks of PR $pr left to expire" >&2; return 0; }
    o=""; { IFS= read -r o <"$d/pr"; } 2>/dev/null || true
    [[ "$o" != "$pr" ]] || rm -rf "$d" 7>&-
  done
  sens_unguard
  return 0
}
on_exit() { case $? in 8 | 9 | 10) ;; *) release_locks ;; esac; }
trap on_exit EXIT

journal="$state/ops/merge-pr$pr.json"
# An unfinished earlier attempt is reconciled before anything else: never merge twice.
if [[ -f "$journal" ]] && [[ "$(jq -r .state "$journal" 2>/dev/null)" =~ ^(intent|unknown|queued|pending)$ ]]; then
  jfull=$(jq -r .head "$journal")
  pr_view state,mergeCommit,headRefOid,autoMergeRequest ||
    { echo "unverified: an earlier merge attempt of PR $pr is unreconciled and the PR is unreadable"; exit 9; }
  now=$got
  case "$(jq -r .state <<<"$now")" in
    MERGED)
      orch_journal "$journal" "$(jq -c --arg at "$(orch_iso "$(orch_now)")" '.state = "merged" | .reconciled_at = $at' "$journal")"
      printf '%s\tpr=%s\thead=%s\t%s\n' "$(orch_iso "$(orch_now)")" "$pr" "$jfull" \
        "merged $(jq -r '.mergeCommit.oid // "-"' <<<"$now") (reconciled earlier attempt $(jq -r .attempt "$journal"))" >>"$state/merges.log"
      echo "merged $pr $(jq -r '.mergeCommit.oid // "-"' <<<"$now") (earlier attempt)"
      exit 0 ;;
    OPEN)
      if [[ "$(jq -r '.autoMergeRequest != null' <<<"$now")" == true ]]; then
        echo "queued: PR $pr is queued to merge on GitHub (earlier attempt); not merging again"; exit 8
      fi
      orch_journal "$journal" "$(jq -c '.state = "superseded"' "$journal")" ;;
    *) orch_journal "$journal" "$(jq -c '.state = "superseded"' "$journal")" ;;
  esac
fi

# The hold file (hold.sh) wins over every mode: a held PR is never merged (#202).
refuse_if_held() {
  local hrc=0 hold
  hold=$(orch_hold_of "$repo" "$pr") || hrc=$?
  case "$hrc" in
    0) log "refused held: $hold"
      echo "held: PR $pr is in the hold file ($hold); $(orch_hold_hint "$hold")"; exit 14 ;;
    1) ;;
    *) release_locks; log "refused: hold file unreadable"
      echo "unverified: the hold file could not be read (hold.sh list); nothing was attempted"; exit 9 ;;
  esac
  # The latest internal review verdict is a gate too: fix-first (or any non-ship) holds (#206).
  # Once the full head is known, a ship verdict pinned to another head must cover it (#210).
  hrc=0
  hold=$(orch_review_hold_of "$repo" "$pr" "${full:-}" "${pbase:-}") || hrc=$?
  case "$hrc" in
    0) log "refused held: $hold"
      if [[ "$hold" == *" review:stale "* ]]; then
        echo "held: PR $pr's ship review is for another head ($hold); review this head and record it (review-ledger.sh record --head)"; exit 14
      fi
      echo "held: PR $pr's latest internal review is not ship ($hold); a newer ship verdict (review-ledger.sh record) clears it"; exit 14 ;;
    1) ;;
    *) release_locks; log "refused: review ledger unreadable"
      echo "unverified: the review ledger could not be read (review-ledger.sh latest); nothing was attempted"; exit 9 ;;
  esac
}
refuse_if_held

# Paused while GitHub's Pull Requests component is down: no attempt, no failure line per pass.
if [[ -f "$state/GITHUB_OUTAGE" ]]; then
  src=0
  st=$(orch_run gh-status.sh) || src=$?
  if ((src == 4)); then
    echo "outage: merging paused since $(cut -f1 "$state/GITHUB_OUTAGE"); githubstatus: $st"; exit 10
  fi
  ((src != 0)) || rm -f "$state/GITHUB_OUTAGE"
fi

if [[ "$admin" == yes ]]; then
  [[ -n "$evidence" ]] || { echo "refused: --admin needs --evidence"; exit 6; }
  ((${#excepts[@]})) || { echo "refused: --admin needs --except-check for each check it bypasses"; exit 6; }
  if [[ "${ORCHESTRATE_ADMIN_MERGE:-0}" != 1 ]]; then
    over=${ORCHESTRATE_FAST_PATH_OVER:-20}
    open="" lrc=0
    if [[ "$api" != rest ]]; then gql_read pr list --repo "$repo" --state open --limit 300 --json number || lrc=$?; fi
    if [[ "$api" == rest ]]; then lrc=0; got=$(orch_rest_pr list --repo "$repo" --limit 300 --tries 3) || lrc=1; fi
    if ((lrc != 0)) || ! open=$(jq length <<<"$got" 2>/dev/null) || [[ ! "$open" =~ ^[0-9]+$ ]]; then
      echo "unverified: the open PR count could not be read for the --admin fast-path check; nothing was attempted"; exit 9
    fi
    if ((open <= over)); then
      echo "refused: --admin is fast-path only ($open open PRs, threshold >$over)"; exit 6
    fi
  fi
fi

pr_view state,isDraft,isCrossRepository,headRefOid,baseRefName,author,mergeable,labels ||
  { echo "unverified: PR $pr could not be read; nothing was attempted"; exit 9; }
info=$got
# A duplicate open PR (supersede-label.sh, #556) is never merged, in any mode, like a hold.
if jq -e '[.labels[]?.name] | index("superseded-candidate") != null' <<<"$info" >/dev/null 2>&1; then
  log "refused held: label superseded-candidate"
  echo "held: PR $pr carries the superseded-candidate label (a newer open PR duplicates it; supersede-label.sh report); closing one of the pair, or removing the label, clears it"; exit 14
fi
# Eligibility, the full head and the base in one jq (#112), separated by US (\x1f).
elig=$(jq -r --arg head "$head" --args '[
  (.state == "OPEN" and (.isDraft | not) and (.isCrossRepository | not)
   and (.headRefOid | startswith($head)) and (.mergeable != "CONFLICTING")
   and (.author.login as $a | $ARGS.positional | index($a) != null)),
  .headRefOid, (.baseRefName // "")] | map(tostring) | join("\u001f")' "${authors[@]}" <<<"$info")
IFS=$'\x1f' read -r ok full pbase <<<"$elig"
if [[ "$ok" != true ]]; then
  echo "ineligible: $(jq -c '{state,isDraft,isCrossRepository,head:.headRefOid[0:9],author:.author.login,mergeable}' <<<"$info")"
  log "refused ineligible"
  exit 3
fi

refuse_if_held

# A PR stacked on a finished base would strand its changes off the default branch (#410): refuse
# it in every mode (--admin and direct mode included) until it is retargeted.
if [[ -n "$pbase" ]]; then
  dflt=$(orch_read_retry 3 gh api "repos/$repo" | jq -r '.default_branch // empty' 2>/dev/null) || dflt=""
  if [[ -z "$dflt" ]]; then
    log "refused: default branch unreadable"; echo "unverified: the default branch of $repo could not be read; nothing was attempted"; exit 9
  fi
  if [[ "$pbase" != "$dflt" ]]; then
    src=0
    sb=$(orch_stacked_base_problem "$repo" "$pbase") || src=$?
    case "$src" in
      0) # "<token> [<target>]": the finished base PR's own base is where to retarget; unknown: the default
        tgt=$dflt note=" (or the branch $pbase was merged into)"
        if [[ "$sb" == *" "* ]]; then tgt=${sb#* }; sb=${sb%% *}; note=""; fi
        log "refused stacked: $sb base=$pbase"
        echo "stacked base: $sb base=$pbase; merging would strand PR $pr off $dflt. Retarget: gh pr edit $pr --base $tgt$note"
        exit 15 ;;
      1) : ;; # a live base: not refused by this rule
      *) log "refused: stacked base $pbase unreadable"
        echo "unverified: the base $pbase of PR $pr could not be checked (its PRs or branch unreadable); nothing was attempted"; exit 9 ;;
    esac
  fi
fi

# ship_covers: is the PR's latest review-ledger.sh verdict a ship that covers $full? 0 yes, 1 no (no
# verdict, another verdict, a ship with no head, or one orch_review_covers rejects); an unreadable
# ledger exits 9. --route-red routes only then: its fix-first must never stand in for a review.
ship_covers() {
  local row rc=0 t p v h base
  row=$(orch_run review-ledger.sh latest --repo "$repo" --pr "$pr" 2>/dev/null) || rc=$?
  ((rc != 3)) || return 1
  if ((rc != 0)); then
    log "refused: review ledger unreadable"
    echo "unverified: the review ledger could not be read (review-ledger.sh latest); nothing was attempted"; exit 9
  fi
  IFS=$'\t' read -r t p v h _ <<<"$row"
  [[ "$v" == ship && -n "$h" && "$h" != - ]] || return 1
  [[ "$full" != "$h"* ]] || return 0
  base=${pbase:-}
  [[ -n "$base" ]] || base=$(orch_default_branch "$repo" 2>/dev/null) || base=""
  orch_review_covers "${ORCHESTRATE_GIT_DIR:-.}" "$p" "$h" "$full" "$base" >/dev/null
}

# route_red DETAIL (--route-red, #666): returns when the BLOCK row is not red with nothing pending,
# when no ship covers the head, or when a failing check's job runs again; otherwise re-runs its
# flakes once per workflow run (exit 17) or records the repair (exit 16); see the header.
route_red() {
  local t fails="" c jl jrc lw lp run v d dl reasons="" out rrc i j lead rfull live mode
  local -a fl=() rc_checks=() rc_runs=() rc_full=() runs=() fx=()
  for t in $1; do
    case "$t" in
      fail:*) fails+=",${t#fail:}" ;;
      pending:* | conflict) return 0 ;;
    esac
  done
  [[ -n "$fails" ]] || return 0
  if ! ship_covers; then
    log "red: not routed: no ship verdict covers ${full:0:9}"
    return 0
  fi
  IFS=, read -r -a fl <<<"${fails#,}"
  for c in "${fl[@]}"; do
    jrc=0; jl=$(orch_run job-log.sh --repo "$repo" --pr "$pr" --check "$c" 2>/dev/null | awk 'NR == 1') || jrc=$?
    lp="" run="" v=""
    case "$jrc" in
      0) read -r _ lp _ <<<"$jl"; run=${lp%/*/*}; run=${run##*/}; [[ "$run" =~ ^[0-9]+$ ]] || run="" ;;
      10) log "red: $c is running again; pending"
        return 0 ;;
      11 | 14) log "red: log of $c not available yet"
        echo "unverified: PR $pr is red ($c) and its log is not available yet; nothing was attempted"; exit 9 ;;
      12 | 13 | 15) # an expired or forbidden log, or no Actions run (a status context or third-party
        # check): it never clears, so it goes to repair with the reason, not to exit 9 forever (#734).
        case "$jrc" in 12) lw="its log expired" ;; 13) lw="its log is forbidden" ;; *) lw="no Actions run to read" ;; esac
        log "red: log of $c unreadable (job-log.sh exit $jrc)"
        reasons+="; $c: $lw (job-log.sh exit $jrc)"
        continue ;;
      *) # a failed read: nothing says the log is gone for good, so poll again.
        log "red: log of $c unreadable (job-log.sh exit $jrc: ${jl:-none})"
        echo "unverified: PR $pr is red ($c) and its log cannot be read (job-log.sh exit $jrc: ${jl:-none}); nothing was attempted"; exit 9 ;;
    esac
    if [[ -n "$run" && -n "$classifier" ]]; then
      v=$(bash -c "$classifier"' "$@"' _ --repo "$repo" --run "$run" 2>/dev/null </dev/null | awk 'NR == 1 { print $1 }') || v=""
    fi
    dl=(--repo "$repo" --pr "$pr" --head "$full" --check "$c" --verdict "$v")
    [[ -z "$lp" || ! -r "$lp" ]] || dl+=(--log "$lp")
    d=$(orch_run failure-triage.sh decide "${dl[@]}" 2>/dev/null | awk 'NR == 1') || d=""
    case "${d%% *}" in
      rerun | rerun-full)
        if [[ -n "$run" ]]; then
          rc_checks+=("$c") rc_runs+=("$run") rc_full+=("${d%% *}")
        else reasons+="; $c: $d (no run to re-run)"; fi ;;
      "" | unverified)
        log "red: failure-triage.sh decide gave no answer for $c: ${d:-none}"
        echo "unverified: PR $pr is red ($c) and failure-triage.sh decide gave no answer; nothing was attempted"; exit 9 ;;
      *) reasons+="; $c: $d" ;;
    esac
  done
  if [[ -z "$reasons" ]]; then
    # One rerun per workflow run: GitHub refuses a second rerun of a run that is in progress, so two
    # flaky checks of one run (a matrix) share it. --full when any of them needs it.
    for i in ${rc_checks[@]+"${!rc_checks[@]}"}; do
      [[ " ${runs[*]-} " != *" ${rc_runs[$i]} "* ]] || continue
      runs+=("${rc_runs[$i]}")
      lead=$i rfull=no
      for j in "${!rc_checks[@]}"; do
        [[ "${rc_runs[$j]}" == "${rc_runs[$i]}" && "${rc_full[$j]}" == rerun-full ]] || continue
        lead=$j rfull=yes; break
      done
      fx=(); [[ "$rfull" == no ]] || fx=(--full)
      rrc=0; out=$(orch_run failure-triage.sh rerun --repo "$repo" --pr "$pr" --head "$full" --check "${rc_checks[$lead]}" \
        --run "${rc_runs[$lead]}" --reason "pr-merge.sh --route-red" ${fx[@]+"${fx[@]}"} 2>&1) || rrc=$?
      case "$rrc" in
        0) ;;
        4) log "refused: head moved during --route-red"; echo "${out:-stale: PR $pr head moved}"; exit 3 ;;
        9) echo "unverified: ${out#unverified: }; PR $pr is red"; exit 9 ;;
        *) reasons+="; ${rc_checks[$lead]}: ${out:-failure-triage.sh rerun exit $rrc}"; continue ;;
      esac
      # The run's other checks were re-run with it: log them as failure-triage.sh does, so the next
      # red of any of them on this head is a second failure, not another rerun.
      mode=""; [[ "$rfull" == no ]] || mode=full-
      for j in "${!rc_checks[@]}"; do
        [[ "$j" != "$lead" && "${rc_runs[$j]}" == "${rc_runs[$lead]}" ]] || continue
        printf '%s\tpr=%s\thead=%s\tcheck=%s\trun=%s\t%s\n' "$(orch_iso "$(orch_now)")" "$pr" "$full" "${rc_checks[$j]}" \
          "${rc_runs[$j]}" "${mode}rerun-requested with ${rc_checks[$lead]} (pr-merge.sh --route-red)" >>"$state/pr-reruns.tsv" || {
          echo "unverified: run ${rc_runs[$j]} of PR $pr was re-run but pr-reruns.tsv could not be written for ${rc_checks[$j]}"; exit 9; }
      done
    done
  fi
  if [[ -z "$reasons" ]]; then
    log "red: re-run once: ${rc_checks[*]} (runs ${runs[*]})"
    echo "rerun: PR $pr is red with nothing pending; re-ran ${rc_checks[*]} once (failure-triage.sh); poll again"
    exit 17
  fi
  reasons=${reasons#; }
  # The head as it is now: a push while the checks were judged voids the verdict.
  if ! pr_view headRefOid; then
    echo "unverified: PR $pr is red ($reasons) and its head could not be read again; nothing was recorded"; exit 9
  fi
  live=$(jq -r '.headRefOid // empty' <<<"$got" 2>/dev/null) || live=""
  if [[ "$live" != "$full" ]]; then
    log "red: head moved to ${live:0:9} before the repair was recorded"
    echo "unverified: PR $pr head moved from ${full:0:9} to ${live:0:9} while it was judged red; nothing was recorded"; exit 9
  fi
  rrc=0; out=$(orch_run review-ledger.sh record --repo "$repo" --pr "$pr" --verdict fix-first --head "$full" \
    --note "red: $reasons" 2>&1) || rrc=$?
  if ((rrc != 0)); then
    log "red: repair not recorded (review-ledger.sh exit $rrc)"
    echo "unverified: PR $pr is red ($reasons) and its repair could not be recorded (review-ledger.sh exit $rrc: ${out:0:200})"; exit 9
  fi
  log "red: to repair: $reasons"
  echo "red: PR $pr is red with nothing pending ($reasons); fix-first recorded for ${full:0:9}: shepherd.sh pass routes the repair"
  exit 16
}

if [[ "$admin" == yes || "${ORCHESTRATE_DIRECT_MERGE:-0}" != 1 ]]; then
  # A fresh readiness row for this exact head. The admin exception covers the named checks only;
  # every other dimension must be clear.
  flags=(--repo "$repo" --pr "$pr")
  for a in "${authors[@]}"; do flags+=(--author "$a"); done
  for c in ${ignores[@]+"${ignores[@]}"}; do flags+=(--ignore-check "$c"); done
  row=$(orch_run pr-ready.sh "${flags[@]}" 2>/dev/null | awk 'NR == 1') || row=""
  IFS=$'\t' read -r _ verdict rhead _ _ detail <<<"$row"
  why=""
  if [[ -z "$row" ]]; then why=" no readiness row for PR $pr"
  elif [[ "$full" != "$rhead"* ]]; then why=" readiness row is for head $rhead, not ${full:0:9}"
  elif [[ "$admin" == no ]]; then
    if [[ "$verdict" != READY ]]; then
      log "refused not ready: $verdict $detail"
      [[ "$route_red" == no || "$verdict" != BLOCK ]] || route_red "$detail"
      echo "not ready: $verdict $detail"
      exit 7
    fi
  elif [[ "$verdict" == BLOCK ]]; then
    for token in $detail; do
      if [[ "$token" == fail:* ]]; then
        IFS=, read -r -a failed <<<"${token#fail:}"
        for f in "${failed[@]}"; do
          grep -qxF -- "$f" < <(printf '%s\n' "${excepts[@]}") || why+=" fail:$f (not excepted)"
        done
      else
        why+=" $token"
      fi
    done
  elif [[ "$verdict" != READY ]]; then why=" $verdict ${detail}"
  fi
  if [[ -n "$why" && "$admin" == no ]]; then
    log "refused:$why"
    echo "refused:$why"
    exit 7
  fi
  if [[ -n "$why" ]]; then
    log "refused admin: blockers beyond the excepted checks:$why"
    echo "refused: --admin covers only ${excepts[*]}; other blockers:$why"
    exit 6
  fi
fi

# A check failing on this head may be bypassed (as advisory via --ignore-check, by --admin, or in
# direct mode) only with --evidence naming why; a lane calling it "infra" is not evidence. Outside
# direct mode the same holds for a check still pending or required but missing, and for a head
# whose checks cannot be read: without --evidence the raw row (no --ignore-check) must prove every
# check read and passing (#428). The raw row is read with --hold-label '' so a hold label cannot
# turn it into a SKIP row that hides the checks; a SKIP row left (a source pr-ready.sh lets no
# caller turn off: the hold file, a review verdict, a draft or fork, each refused above unless it
# changed since) is unproven in every mode unless ready-but-skipped (#435). Non-check blockers
# (conflict, mergeable=, behind, skip reasons) are the readiness gate's business, or deliberately
# ungated in direct mode; a token or verdict not known here fails closed.
if [[ -z "$evidence" ]] && { ((${#ignores[@]})) || [[ "${ORCHESTRATE_DIRECT_MERGE:-0}" == 1 ]]; }; then
  rflags=(--repo "$repo" --pr "$pr" --no-threads --hold-label '')
  for a in "${authors[@]}"; do rflags+=(--author "$a"); done
  raw=$(orch_run pr-ready.sh "${rflags[@]}" 2>/dev/null | awk 'NR == 1') || raw=""
  if [[ -z "$raw" ]]; then
    log "refused: check state unreadable and no --evidence"
    echo "refused: the head's checks could not be read; a merge past them needs --evidence"; exit 6
  fi
  IFS=$'\t' read -r _ rverdict _ _ _ rdetail <<<"$raw"
  read -r -a rtokens <<<"$rdetail"
  failing="" pend="" missing="" unread="" unproven="" hidden=""
  case "$rverdict" in
    READY | BEHIND) ;;
    WAIT | BLOCK | SKIP)
      # A SKIP row shows its exclusion, not its checks, unless it would otherwise be READY.
      [[ "$rverdict" != SKIP || " $rdetail " == *" ready-but-skipped "* ]] || hidden=" SKIP $rdetail"
      for token in ${rtokens[@]+"${rtokens[@]}"}; do
        case "$token" in
          fail:*) failing+=",${token#fail:}" ;;
          pending:*) pend+=",${token#pending:}" ;;
          missing-required:*) missing+=",${token#missing-required:}" ;;
          checks=unknown | policy=unknown) unread+=" $token" ;;
          conflict | mergeable=* | behind | threads=* | ready-but-skipped | draft | fork | hold | review:* | label:* | branch | -) ;;
          *) unproven+=" $token" ;;   # few-checks=<n>, and anything this probe does not know
        esac
      done ;;
    *) hidden=" verdict ${rverdict:-?}" ;;   # an unknown verdict says nothing about checks (#435)
  esac
  failing=${failing#,} pend=${pend#,} missing=${missing#,} unread=${unread# } unproven=${unproven# } hidden=${hidden# }
  # Direct mode deliberately merges without waiting for CI: only a failing check, or a SKIP row
  # that hides whether one fails, needs evidence there. The pending, missing and unreadable rules
  # guard --ignore-check on a gated merge.
  if [[ "${ORCHESTRATE_DIRECT_MERGE:-0}" == 1 ]]; then pend="" missing="" unread="" unproven=""; fi
  unproven="$hidden${hidden:+${unproven:+ }}$unproven"
  if [[ -n "$failing" ]]; then
    log "refused: failing on the head without --evidence: $failing"
    echo "refused: $failing failing on this head; bypassing a failing check needs --evidence (the classifier verdict or flake entry)"
    exit 6
  elif [[ -n "$pend" ]]; then
    log "refused: pending on the head without --evidence: $pend"
    echo "refused: $pend pending on this head; merging before it reports needs --evidence (or wait for it)"
    exit 6
  elif [[ -n "$missing" ]]; then
    log "refused: missing on the head without --evidence: $missing"
    echo "refused: required $missing missing on this head; merging without it needs --evidence"
    exit 6
  elif [[ -n "$unread" ]]; then
    log "refused: check state unreadable and no --evidence: $unread"
    echo "refused: the head's checks could not be read ($unread); a merge past them needs --evidence"
    exit 6
  elif [[ -n "$unproven" ]]; then
    log "refused: check state unproven and no --evidence: $unproven"
    echo "refused: the head's checks are not proven passing ($unproven); a merge past them needs --evidence"
    exit 6
  fi
fi

# Bot-review policy (review-gate.sh; no review-policy file or policy off: no reads, no effect).
review=""
if [[ -f "$state/review-policy" && "$(awk 'NR == 1 { print $1 }' "$state/review-policy")" != off ]]; then
  src=0
  review=$(orch_run review-gate.sh check --repo "$repo" --pr "$pr" --head "$full") || src=$?
  case "$src" in
    0) ;;
    3) log "refused review: $review"; echo "needs review: $review (review-gate.sh policy)"; exit 13 ;;
    *) log "refused: review state unreadable: $review"; echo "unverified: review state of PR $pr unreadable; nothing was attempted"; exit 9 ;;
  esac
fi

# Merge-sensitive paths: lock each touched pattern, then require a head that contains the base or a
# passing merge-result check. Locks are taken before the check so no other merge moves the base
# over the same path between the check and this merge.
src=0
# The head it judges goes along: a PR of 250+ commits is walked from it (#575).
spats=$(orch_run merge-sensitive.sh paths --repo "$repo" --pr "$pr" --head "$full") || src=$?
# A failure with nothing printed (a crash, a usage exit) still names itself (#582): merge-queue.sh
# holds an item on an `unverified: ...; nothing was attempted` line, and an unnamed one reads as a
# merge whose outcome is unknown.
((src == 0)) || [[ -n "$spats" ]] || spats="unverified: merge-sensitive.sh paths exited $src with no output"
if ((src)); then
  log "refused: $spats"; echo "$spats; nothing was attempted"; exit 9
fi
if [[ -n "$spats" ]]; then
  mkdir -p "$lockdir"
  ttl=${ORCHESTRATE_SENSITIVE_LOCK_TTL:-900}
  # The dirs and the time first: no child runs while the guard is held but the file operations.
  sdirs=()
  while IFS= read -r p; do sdirs+=("$lockdir/sensitive-$(printf '%s' "$p" | cksum | cut -d' ' -f1)"); done <<<"$spats"
  snow=0; orch_now_into snow
  if ! sens_guard; then
    log "busy: could not take $sflock"
    echo "busy: another run is taking or releasing a merge-sensitive lock ($sflock); try again"
    trap - EXIT # this run took no lock yet: nothing to release, and no second wait for the flock
    exit 12
  fi
  si=0
  while IFS= read -r p; do
    d=${sdirs[si]} si=$((si + 1))
    if ! mkdir "$d" 7>&- 2>/dev/null; then
      # Judged and broken only here, under the guard: every new run writes pr, pattern and at
      # under it too, so a dir with no at is a killed writer's or an older copy's, mid-write.
      owner="" at="" age=""
      { IFS= read -r owner <"$d/pr"; } 2>/dev/null || true
      { IFS= read -r at <"$d/at"; } 2>/dev/null || true
      if [[ "$owner" != "$pr" ]]; then
        if [[ "$at" =~ ^[0-9]+$ ]]; then
          # Busy or not by the numbers alone, never by whether the time could be formatted.
          if ((snow - at < ttl)); then since="since $(exec 7>&-; orch_iso "$at" 2>/dev/null || echo "epoch $at")"; else since=""; fi
        else
          # No at: busy until the dir itself is TTL old (its mtime, on the real clock).
          age=$(exec 7>&-; perl -e 'my @s = stat shift or exit 1; print time - $s[9]' "$d" 2>/dev/null) || age=""
          [[ "$age" =~ ^[0-9]+$ ]] && ((age >= ttl)) && since="" || since="being written"
        fi
        if [[ -n "$since" ]]; then
          sens_unguard
          log "busy: PR ${owner:-?} holds the merge lock of sensitive path $p"
          echo "busy: PR ${owner:-?} is merging over merge-sensitive path $p (lock $since); try again after it"
          exit 12
        fi
      fi
      rm -rf "$d" 7>&-
      mkdir "$d" 7>&- 2>/dev/null || { sens_unguard; echo "busy: lost the race for the lock of $p; try again"; exit 12; }
    fi
    printf '%s\n' "$pr" >"$d/pr"; printf '%s\n' "$p" >"$d/pattern"; printf '%s\n' "$snow" >"$d/at"
  done <<<"$spats"
  sens_unguard
  cflags=(check --repo "$repo" --pr "$pr" --head "$full")
  [[ -z "$mcheck" ]] || cflags+=(--worktree "$mwt" --check-cmd "$mcheck")
  src=0
  sout=$(orch_run merge-sensitive.sh "${cflags[@]}") || src=$?
  ((src == 0 || src == 3)) || [[ -n "$sout" ]] || sout="unverified: merge-sensitive.sh check exited $src with no output"
  case "$src" in
    0) log "sensitive $sout" ;;
    3) log "refused $sout"; echo "$sout"; exit 11 ;;
    *) release_locks; log "refused: $sout"; echo "$sout; nothing was attempted"; exit 9 ;;
  esac
fi

log() { printf '%s\tpr=%s\thead=%s\t%s\n' "$(orch_iso "$(orch_now)")" "$pr" "$full" "$*" >>"$state/merges.log"; }
# A hold set while the gates above ran (by hand, or when a fix pass starts) still stops the merge.
refuse_if_held
args=("--$method" --match-head-commit "$full")
[[ "$admin" == yes ]] && args+=(--admin)
via=""
[[ "$api" != rest ]] || via=" api=rest"
attempt="$(orch_now)-$$"
orch_journal "$journal" "$(jq -cn --arg repo "$repo" --argjson pr "$pr" --arg head "$full" --arg attempt "$attempt" \
  --arg at "$(orch_iso "$(orch_now)")" --arg method "$method" --arg admin "$admin" --arg api "$api" \
  '{op: "merge", repo: $repo, pr: $pr, head: $head, attempt: $attempt, method: $method, admin: $admin,
    api: $api, state: "intent", started_at: $at}')"
jset() { orch_journal "$journal" "$(jq -c --arg s "$1" --arg d "${2:-}" '.state = $s | .detail = $d' "$journal")"; }
diag="$state/ops/merge-pr$pr-$attempt.out"
# A 5xx, or GitHub saying the merge is already in progress: pending, never success or failure.
pending_kind() {
  if grep -qi 'merge already in progress' "$diag"; then echo in-progress
  elif grep -qiE 'HTTP 5[0-9][0-9]|bad gateway|service unavailable|gateway time-?out|internal server error' "$diag"; then
    echo 5xx
  fi
  return 0
}
tries=${ORCHESTRATE_MERGE_TRIES:-3} backoff=${ORCHESTRATE_MERGE_BACKOFF:-60} round=1 send=yes rc=0 out=""
((backoff >= 60)) || backoff=60
while :; do
  if [[ "$send" == yes ]]; then
    ((round == 1)) || diag="$state/ops/merge-pr$pr-$attempt-r$round.out"
    rc=0
    if [[ "$api" == rest ]]; then
      # REST: sha binds the merge to the judged head (409 when it moved; 405 not mergeable).
      gh api -X PUT "repos/$repo/pulls/$pr/merge" -f merge_method="$method" -f sha="$full" >"$diag" 2>&1 || rc=$?
    else
      gh pr merge "$pr" --repo "$repo" "${args[@]}" >"$diag" 2>&1 || rc=$?
    fi
    out=$(tail -1 "$diag")
  fi
  # Reconcile: bounded reads of the PR; its state decides, never the merge's exit code.
  if ! pr_view state,mergeCommit,headRefOid,autoMergeRequest; then
    jset unknown "merge exit $rc; readback failed"
    log "unverified: merge exit $rc, readback failed; attempt $attempt; output in $diag"
    echo "unverified: the merge of PR $pr may or may not have happened (exit $rc, readback failed); run again to reconcile"
    exit 9
  fi
  after=$got
  # State and merge commit, head (or "" / "-" when absent) and queued, in one jq (#112).
  readback=$(jq -r '["\(.state) \(.mergeCommit.oid // "-")", (.headRefOid // ""), (.headRefOid // "-"),
    (.autoMergeRequest != null)] | map(tostring) | join("\u001f")' <<<"$after")
  IFS=$'\x1f' read -r final after_head after_now after_queued <<<"$readback"
  # Only a still-OPEN PR at the judged head, not queued, can be pending.
  [[ "$final" == OPEN* && "$after_head" == "$full" && "$after_queued" != true ]] || break
  kind=$(pending_kind)
  [[ -n "$kind" ]] || break
  src=0
  st=$(orch_run gh-status.sh) || src=$?
  log "pending: $kind (exit $rc: $out); githubstatus: $st"
  if ((src == 4)); then
    printf '%s\t%s\n' "$(orch_iso "$(orch_now)")" "$st" >"$state/GITHUB_OUTAGE"
    jset pending "$kind; outage: $st"
    echo "outage: GitHub reports $st; the merge of PR $pr is pending and merging is paused (do not merge again; a rerun reconciles)"
    exit 10
  fi
  if ((round >= tries)); then
    jset pending "$kind: $out"
    echo "pending: the merge of PR $pr got $kind ($out) and the PR is still OPEN after $round rounds; githubstatus: $st; a rerun reconciles"
    exit 10
  fi
  if [[ "${ORCHESTRATE_MERGE_FAKE_SLEEP:-0}" == 1 ]]; then echo "pr-merge: wait $backoff" >&2; else sleep "$backoff"; fi
  backoff=$((backoff * 2)) round=$((round + 1))
  if [[ "$kind" == 5xx ]]; then send=yes; else send=no; fi
done
if [[ "$final" == MERGED* ]]; then
  rm -f "$state/GITHUB_OUTAGE"
  jset merged "${final#MERGED }"
  log "merged ${final#MERGED } method=$method admin=$admin${evidence:+ evidence=$evidence}${review:+ review=$review}$via"
  if [[ "$review" == "ok unreviewed"* ]]; then
    orch_run review-gate.sh ledger add --repo "$repo" --pr "$pr" --head "$full" --note "${review#ok unreviewed }" >/dev/null ||
      echo "warning: merged PR $pr without a review but the unreviewed-merges ledger write failed" >&2
  fi
  echo "merged $pr ${final#MERGED }"
elif [[ "$after_head" != "$full" ]]; then
  now=$after_now
  jset rejected "head moved to $now"
  log "refused head moved during merge to ${now:0:9}: $out"
  echo "head moved during merge: judged ${full:0:9}, now ${now:0:9}; re-judge it"
  exit 3
elif [[ "$final" == OPEN* ]] && { [[ "$after_queued" == true ]] ||
  { ((rc == 0)) && grep -qiE 'queue|auto-?merge|will be (automatically )?merged' "$diag"; }; }; then
  jset queued "$out"
  log "queued on GitHub: $out"
  echo "queued: GitHub accepted the merge of PR $pr but has not merged it yet ($out); do not merge again"
  exit 8
else
  jset rejected "exit $rc: $out"
  log "failed: exit $rc: $out"
  echo "merge failed: $out"
  exit 5
fi
