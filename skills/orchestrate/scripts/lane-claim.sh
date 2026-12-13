#!/usr/bin/env bash
# Duplicate-work guard: before a lane starts, refuse it when another active lane or an open PR
# already covers the same issue or overlapping files. Keeps <state dir>/lanes.tsv.
#
# Usage: lane-claim.sh check --issues N[,M] --files PATH[,PATH] [--repo OWNER/REPO]
#        lane-claim.sh add   --worktree DIR --branch B --issues N[,M] --files PATH[,PATH]
#                            [--agent NAME] [--repo OWNER/REPO]
#        lane-claim.sh set   --worktree DIR --status STATUS [--repo OWNER/REPO]
#        lane-claim.sh rekey --worktree DIR --to NEW [--repo OWNER/REPO]
#        lane-claim.sh on-issue --issues N[,M] [--repo OWNER/REPO]
#        lane-claim.sh closed [--repo OWNER/REPO]
#   check  reads the active rows of lanes.tsv and every open PR (its closing issues, a title or
#          body phrase "closes/fixes/resolves/part of #N", and its changed files) and prints "ok" or
#          one "conflict: ..." line per overlap. Any other "#N" in a title or body is only a warning
#          on stderr (#530). A path ending in "/" covers everything under it.
#   add    the same check, then appends the lane as `active` (under a lock, so two launches cannot
#          both pass). Refused when the check finds a conflict.
#          Lane branches are named work/<first issue>-<slug>; add notes any other name on stderr
#          (not refused: the merge loop selects PRs by author and readiness, never by branch name).
#   set    sets an active lane's status (last column), e.g. merged, closed, done, abandoned: those
#          end it. Rows already ended keep theirs; no active lane DIR is exit 3.
#   rekey  renames an active lane's key (first column) to NEW, keeping its issues and files claimed
#          throughout: an external agent lane reserved before its session ID was known
#          (external-lane.sh bind, #433). Refused (exit 3) when there is no active lane DIR, or NEW
#          is already an active lane.
#   on-issue  prints one "stop: lane WT branch B agent A issue N" line per active lane on one of
#          the issues (nothing when none); issue-close.sh runs it after every close.
#   closed prints the same stop lines for every active lane any of whose issues is now closed on
#          GitHub, however it closed (merged PR, owner, sweep). Send each lane a stop message, then
#          `set --status closed` once it has stopped.
# lanes.tsv columns: worktree  branch  issues  files  agent  status
# GraphQL refused (Claude Code cloud sessions answer `gh pr list` with HTTP 403):
# ORCHESTRATE_GH_API=auto (default) then reads the open PRs over REST (gh-rest-pr.sh): the list,
# plus each PR's files only when --files is given. Closing issues come from the PR body there
# ("Fixes #N"), not from issues linked by hand in the sidebar. =rest skips the GraphQL attempt,
# =graphql never falls back. A refusal is remembered 12 hours (<state root>/gh-no-graphql).
# Lock (#520): add, set and rekey run under a kernel flock on <state dir>/.lanes.flock (fd 9; the kernel
# drops it when the run ends, SIGKILL included) and, holding it, the directory <state dir>/.lanes.lock
# with the holder's pid and start time, which older copies (mkdir, rmdir over 5 minutes) still wait
# on. Holding the flock, a run removes a .lanes.lock whose holder is dead (pid gone, or alive with
# another start time) or that has no pid and is over 10 minutes old, after re-reading pid and start
# just before the removal; only the flock holder judges or removes it, so two waiters never both
# break it, and a live holder's lock is never broken, however long it holds it (a REST read with
# --files can take minutes). Every child run while the lock is held gets fd 9 closed, so a gh read
# left running by a killed holder never keeps the lock (models/lane-claim-lock). A run frees the
# lock (its own, or a dead holder's) by renaming .lanes.lock to a tombstone, .lanes.lock.dead.*,
# then removing that, so a run killed mid-release leaves no pid-less .lanes.lock to wait out (#531);
# the next flock holder removes the tombstone, which older copies ignore. An older copy
# does not see the flock and can overlap a new run between the new run's mkdir and its pid write;
# it cannot break a new holder's lock (its rmdir fails on the non-empty dir), but nor can it clear
# a dead new holder's, so it exits 4 until a new copy runs: update every copy together. Waits $ORCHESTRATE_LANE_CLAIM_WAIT seconds (default 30) for the lock, then exit 4.
# Exit: 0 ok | 3 conflict | 4 the open PRs (check, add) or an issue (closed: the others are still
#       printed) could not be read; no verdict, see gh-read.sh; or lanes.tsv is locked | 2 usage
set -euo pipefail
# This script's directory with no subshell or dirname process: every script start pays for it (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"
orch_gh_priority normal

case "${1:-}" in -h | --help) orch_usage; exit 0 ;; -*) echo "lane-claim.sh: unknown argument: $1" >&2; exit 2 ;; esac
cmd=${1:-}
if [[ -n "$cmd" ]]; then shift; fi
repo="" issues="" files="" worktree="" branch="" agent="-" status="" to=""
while (($#)); do
  case "$1" in
    --repo) repo=$2; shift 2 ;;
    --issues) issues=$2; shift 2 ;;
    --files) files=$2; shift 2 ;;
    --worktree) worktree=$2; shift 2 ;;
    --branch) branch=$2; shift 2 ;;
    --agent) agent=$2; shift 2 ;;
    --status) status=$2; shift 2 ;;
    --to) to=$2; shift 2 ;;
    -h | --help) orch_usage; exit 0 ;;
    *) echo "lane-claim.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done
case "$cmd" in
  check) [[ -n "$issues$files" ]] || { orch_usage >&2; exit 2; } ;;
  add) [[ -n "$worktree" && -n "$branch" && -n "$issues$files" ]] || { orch_usage >&2; exit 2; } ;;
  set) [[ -n "$worktree" && -n "$status" ]] || { orch_usage >&2; exit 2; } ;;
  rekey) [[ -n "$worktree" && -n "$to" && "$to" != *[[:space:]]* ]] || { orch_usage >&2; exit 2; } ;;
  on-issue) [[ -n "$issues" ]] || { orch_usage >&2; exit 2; } ;;
  closed) ;;
  *) orch_usage >&2; exit 2 ;;
esac
api=$(orch_gh_api lane-claim.sh) || exit 2
repo=$(orch_repo "$repo")
state=$(orch_state_dir "$repo")
lanes="$state/lanes.tsv"
touch "$lanes"
# The lock (see the header): the flock on $flockf (fd 9), then, holding it, the directory $lock with
# files pid and start (the protocol of device-lock.sh's guard; approval-refresh.sh takes the same
# flock). Every child run while it is held closes fd 9 (9>&-, or exec 9>&- first in a $(...)).
lock="$state/.lanes.lock" flockf="$state/.lanes.flock" locked=no mystart="" o_pid="" o_start=""
lock_wait=${ORCHESTRATE_LANE_CLAIM_WAIT:-30}
case "$cmd" in add | set | rekey)
  [[ "$lock_wait" =~ ^[0-9]+$ ]] && lock_wait=$((10#$lock_wait)) || { echo "lane-claim.sh: ORCHESTRATE_LANE_CLAIM_WAIT must be whole seconds" >&2; exit 2; } ;;
esac
flock_try() { perl -MFcntl=:flock -e 'open(my $f, ">&=", 9) or exit 2; flock($f, LOCK_EX|LOCK_NB) or exit 1'; }
# proc_start PID: its start time (ps lstart, spaces squeezed), empty when it is gone.
proc_start() { ps -o lstart= -p "$1" 2>/dev/null 9>&- | sed 's/^ *//; s/ *$//; s/  */ /g' 9>&- || true; }
read_owner() {
  o_pid="" o_start=""
  { read -r o_pid <"$lock/pid"; } 2>/dev/null || true
  { read -r o_start <"$lock/start"; } 2>/dev/null || true
}
own_lock() { read_owner; [[ "$o_pid" == "$$" && "$o_start" == "$mystart" ]]; }
# owner_alive PID START: PID runs and, when START is known, still has that start time.
owner_alive() {
  kill -0 "$1" 2>/dev/null || ps -p "$1" >/dev/null 2>&1 9>&- || return 1
  [[ -z "$2" || "$(exec 9>&-; proc_start "$1")" == "$2" ]]
}
# lock_busy (with the flock held): 0 while $lock is a live holder's, or pid-less and under 10
# minutes old; 1 when it is gone or was just removed as dead, so the caller tries mkdir again.
lock_busy() {
  local p s
  [[ -d "$lock" ]] || return 1
  read_owner; p=$o_pid s=$o_start
  if [[ -z "$p" ]]; then
    [[ -n "$(exec 9>&-; find "$lock" -maxdepth 0 -mmin +10 2>/dev/null)" ]] || return 0
  elif [[ "$p" =~ ^[0-9]+$ ]] && owner_alive "$p" "$s"; then
    return 0
  fi
  # Remove it only while it is still the lock judged, and holds nothing else (else leave it, and wait).
  read_owner
  [[ "$o_pid" == "$p" && "$o_start" == "$s" ]] || return 0
  [[ -z "$(exec 9>&-; find "$lock" -mindepth 1 -maxdepth 1 ! -name pid ! -name start 2>/dev/null)" ]] || return 0
  echo "lane-claim.sh: removing $lock, a lock whose holder is gone${p:+ (pid $p)}" >&2
  bury || return 0
  return 1
}
# bury (with the flock held): rename $lock to a tombstone, $lock.dead.<pid>.<random>, in one step,
# then remove the tombstone. A run killed between the two leaves a tombstone, which no run waits
# on, never a pid-less $lock that blocks every run for 10 minutes (#531); the next flock holder
# sweeps it (sweep). Test-only: with ORCHESTRATE_LANE_CLAIM_TEST_PAUSE=DIR, between the two it
# marks DIR/buried and waits (10 s at most) for DIR/go.
bury() {
  local t="$lock.dead.$$.$RANDOM" d=${ORCHESTRATE_LANE_CLAIM_TEST_PAUSE:-} i
  mv "$lock" "$t" 9>&- 2>/dev/null || return 1
  if [[ -n "$d" ]]; then touch "$d/buried" 9>&-; for ((i = 0; i < 100; i++)); do [[ -e "$d/go" ]] && break; sleep 0.1 9>&-; done; fi
  rm -rf "$t" 9>&-
}
# sweep (on taking the flock): remove the tombstones of runs killed mid-bury. Every run holds the
# flock while it buries, so a tombstone the flock holder sees is no live run's.
sweep() {
  local t
  for t in "$lock".dead.*; do [[ ! -d "$t" ]] || rm -rf "$t" 9>&-; done
}
# unlock (the EXIT trap): remove the directory while it is still this run's; the kernel drops the
# flock when fd 9 closes.
unlock() {
  if [[ "$locked" == yes ]] && own_lock; then bury || true; fi
  locked=no
  exec 9>&-
}
# take_dir (with the flock held): mkdir $lock; when it is there, judge it, and mkdir again at once
# if it was gone or removed as dead.
take_dir() {
  mkdir "$lock" 9>&- 2>/dev/null && return 0
  lock_busy && return 1
  mkdir "$lock" 9>&- 2>/dev/null
}
with_lock() { # serialize writers
  local i rc flocked=no
  mystart=$(proc_start $$)
  { exec 9>>"$flockf"; } 2>/dev/null || { echo "lane-claim.sh: cannot open $flockf" >&2; exit 4; }
  trap unlock EXIT
  for ((i = 0; i <= lock_wait * 10; i++)); do
    if [[ "$flocked" == no ]]; then
      rc=0; flock_try || rc=$?
      ((rc <= 1)) || { echo "lane-claim.sh: cannot lock $flockf (perl flock exit $rc)" >&2; exit 4; }
      ((rc == 1)) || { flocked=yes; sweep; }
    fi
    if [[ "$flocked" == yes ]]; then
      if take_dir; then
        locked=yes
        # start first: a run killed before its pid write leaves a pid-less lock, judged by age.
        if { printf '%s\n' "$mystart" >"$lock/start" && printf '%s\n' "$$" >"$lock/pid"; } 2>/dev/null && own_lock; then
          "$@"
          return
        fi
        bury || true # one step, as a release: a kill here leaves a tombstone, not a pid-less lock
        echo "lane-claim.sh: could not write the owner of $lock" >&2; exit 4
      fi
    fi
    ((i == lock_wait * 10)) || sleep 0.1 9>&-
  done
  echo "lane-claim.sh: lanes.tsv is locked" >&2; exit 4
}

# conflicts: prints one line per overlap with an active lane or an open PR.
conflicts() {
  local prs rc=0 n f
  if [[ "$api" != rest ]]; then
    prs=$(orch_gql_read 4 --json gh pr list --repo "$repo" --state open --limit 200 \
      --json number,title,body,closingIssuesReferences,files) || rc=$?
    if ((rc == 2)); then api=rest
    elif ((rc != 0)); then echo "unreadable"; return; fi
  fi
  if [[ "$api" == rest ]]; then
    prs=$(orch_rest_pr list --repo "$repo" --limit 200 --tries 3) || { echo "unreadable"; return; }
    if [[ -n "$files" ]]; then
      for n in $(jq -r '.[].number' <<<"$prs"); do
        f=$(orch_rest_pr files --repo "$repo" --pr "$n" --tries 3) || { echo "unreadable"; return; }
        prs=$(jq -c --argjson n "$n" --slurpfile f <(printf '%s\n' "$f") 'map(if .number == $n then .files = $f[0] else . end)' <<<"$prs")
      done
    fi
  fi
  # The PR list travels as a file, not an argument: one argument is capped at 128 KiB (#121).
  jq -rn --arg issues "$issues" --arg files "$files" --rawfile lanes "$lanes" --slurpfile prs <(printf '%s\n' "$prs") '
    def list: split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(length > 0));
    def overlaps($a; $b): $a == $b or ($a | endswith("/") and ($b | startswith($a))) or ($b | endswith("/") and ($a | startswith($b)));
    ($issues | list) as $want_i | ($files | list) as $want_f
    | ([$lanes | split("\n")[] | select(length > 0 and (startswith("#") | not)) | split("\t")
        | select(length >= 6 and (.[5] | IN("done", "merged", "closed", "abandoned") | not))
        | {wt: .[0], issues: (.[2] | list), files: (.[3] | list)}]) as $active
    | ($active[] as $l
       | ($want_i[] | select(. as $i | $l.issues | index($i)) | "conflict: lane \($l.wt) has issue \(.)"),
         ([$want_f[] as $f | $l.files[] | select(overlaps(.; $f)) | $f] | unique[] | "conflict: lane \($l.wt) owns \(.)")),
      ($prs[0][] as $p
       | (($p.title // "") + " " + ($p.body // "")) as $text
       | (def closes($i): $text | test("\\b(close[sd]?|fix(e[sd])?|resolve[sd]?|part of)\\s+#" + $i + "\\b"; "i");
          def covers($i): (($p.closingIssuesReferences // []) | map(.number | tostring) | index($i)) or closes($i);
          ($want_i[] | select(. as $i | covers($i)) | "conflict: PR \($p.number) covers issue \(.)"),
          ($want_i[] | select(. as $i | (covers($i) | not) and ($text | test("#" + $i + "\\b")))
           | "warning: PR \($p.number) mentions #\(.) without closing it")),
         ([$want_f[] as $f | ($p.files // [])[] | .path | select(overlaps(.; $f) or overlaps($f; .)) | $f] | unique[]
          | "conflict: PR \($p.number) touches \(.)"))'
}

check_and() {
  local c w
  # exec 9>&- first: this subshell and the gh reads it runs must not keep the lock (see with_lock).
  c=$(exec 9>&-; conflicts)
  if [[ "$c" == unreadable ]]; then echo "unverified: open PRs could not be read; not starting"; exit 4; fi
  # A passing "#N" mention is a warning on stderr, not a conflict (#530).
  w=$(grep '^warning: ' <<<"$c" || true); c=$(grep -v '^warning: ' <<<"$c" || true)
  if [[ -n "$w" ]]; then printf '%s\n' "$w" >&2; fi
  if [[ -n "$c" ]]; then printf '%s\n' "$c"; exit 3; fi
  "$@"
}

append() {
  printf '%s\t%s\t%s\t%s\t%s\tactive\n' "$worktree" "$branch" "$issues" "$files" "$agent" >>"$lanes"
  echo "ok: lane $worktree claimed issues ${issues:--} files ${files:--}"
  [[ -z "$issues" || "$branch" == "work/${issues%%,*}-"?* ]] ||
    echo "note: branch $branch is not named work/${issues%%,*}-<slug> (the lane branch standard)" >&2
}
# set_status: only the active row keyed $worktree changes; an ended row with the same key (an
# ext: key reserved or bound again, a worktree path reused) keeps its status.
set_status() {
  awk -F'\t' -v OFS='\t' -v wt="$worktree" -v st="$status" '
    !/^#/ && NF >= 6 && $1 == wt && $NF !~ /^(done|merged|closed|abandoned)$/ { $NF = st; hit = 1 }
    { print }
    END { if (!hit) exit 3 }' "$lanes" >"$lanes.tmp" 9>&- || { rm -f "$lanes.tmp" 9>&-; echo "no active lane $worktree"; exit 3; }
  mv "$lanes.tmp" "$lanes" 9>&-
  echo "lane $worktree: $status"
}

# rekey_lane: the active row keyed $worktree takes the key $to, in one write under the lock.
rekey_lane() {
  local rc=0
  awk -F'\t' -v OFS='\t' -v wt="$worktree" -v to="$to" '
    function live() { return !/^#/ && NF >= 6 && $NF !~ /^(done|merged|closed|abandoned)$/ }
    live() && $1 == to { dup = 1 }
    live() && $1 == wt && !hit { $1 = to; hit = 1 }
    { print }
    END { if (dup) exit 5; if (!hit) exit 3 }' "$lanes" >"$lanes.tmp" 9>&- || rc=$?
  if ((rc != 0)); then
    rm -f "$lanes.tmp" 9>&-
    if ((rc == 5)); then echo "lane $to is already active"; else echo "no active lane $worktree"; fi
    exit 3
  fi
  mv "$lanes.tmp" "$lanes" 9>&-
  echo "lane $worktree: now $to"
}

# active_rows: the lanes that have not ended, as worktree<TAB>branch<TAB>issues<TAB>agent.
active_rows() {
  awk -F'\t' -v OFS='\t' '!/^#/ && NF >= 6 && $NF !~ /^(done|merged|closed|abandoned)$/ { print $1, $2, $3, $5 }' "$lanes"
}
# stop_lines ISSUES: one stop line per active lane on any of the comma-separated issues.
stop_lines() {
  local wt br iss ag i
  while IFS=$'\t' read -r wt br iss ag; do
    for i in ${iss//,/ }; do
      if [[ ",$1," == *",$i,"* ]]; then echo "stop: lane $wt branch $br agent $ag issue $i"; fi
    done
  done < <(active_rows)
}
closed_lanes() {
  local all i st rc=0 shut=""
  all=$(active_rows | cut -f3 | tr ',' '\n' | awk 'NF && !seen[$0]++')
  for i in $all; do
    if ! st=$(orch_read_retry 3 gh issue view "$i" --repo "$repo" --json state); then
      echo "unverified: issue $i could not be read" >&2; rc=4; continue
    fi
    [[ "$(jq -r .state <<<"$st")" != CLOSED ]] || shut+="$i,"
  done
  [[ -z "$shut" ]] || stop_lines "${shut%,}"
  return "$rc"
}

case "$cmd" in
  check) check_and echo ok ;;
  on-issue) stop_lines "$issues" ;;
  closed) closed_lanes ;;
  add) with_lock check_and append ;;
  set) with_lock set_status ;;
  rekey) with_lock rekey_lane ;;
esac
