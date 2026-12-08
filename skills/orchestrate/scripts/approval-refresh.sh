#!/usr/bin/env bash
# Refresh a PR's approval file after the base branch moved (#441). An approval-file gate (a CI job
# that compares output with approvals a lane committed, e.g. visual-regression screenshots) keys
# its approvals to a base: every merge to the default branch can make them stale, and each green PR
# needs the repo's approve command run again on its head merged with the new base.
#
# Usage: approval-refresh.sh --pr N [--repo OWNER/NAME] [--cmd 'APPROVE COMMAND'] [--repo-dir DIR]
#                            [--dry-run]
#   --pr        the PR to refresh (open, head branch in this repository: a fork head is refused)
#   --cmd       the approve command, run with `bash -c` in the PR's worktree; default APPROVE_CMD from
#               the per-repo config
#   --repo-dir  a checkout of the repository (default $ORCHESTRATE_GIT_DIR, else the working directory)
#   --dry-run   print what it would do (reuse or create the worktree, merge, run) and change nothing
# Config: <state dir>/approval-refresh.env, one KEY=value per line (# comments; read, never
# sourced), kept next to the other per-repo state:
#   APPROVE_CMD=...      the approve command (--cmd wins)
#   APPROVALS_FILE=...   the approvals file, relative to the worktree root: the one path removed
#                        when every entry is unchanged
#   APPROVALS_DIR=...    optional: a directory the approve command also writes to (screenshots)
#                        At least one of the two is required: they are the only paths the run may
#                        change and the only paths `next:` stages.
#   APPROVAL_CHECK=...   the gate's check name; merge-pass.sh lists a PR whose only failing check
#                        is this one as a `refresh` row instead of leaving it blocked
# Steps: read the PR (head branch, head SHA, base); fetch; refuse a branch some other writer owns (a
# fresh pr-claim.sh claim on the PR; an active row for the branch or its worktree in
# <state dir>/lanes.tsv unless that lane is idle: its worktree clean and no process working under it,
# spectra owner --under via proc_cwds, else `lane <worktree> is busy`); reuse the worktree already
# checked out on the head branch (`git worktree list --porcelain`; it must be clean), else create one
# at `wt-root.sh path approval-refresh-<N>`: never a second one for the same branch. A reused worktree
# that only trails the PR head is fast-forwarded to the PR head SHA; one that is ahead of it or has
# diverged fails (`local branch has commits not on the PR`) and nothing changes. The run holds a lock,
# a kernel flock on `<the worktree's git dir>/approval-refresh.flock` (#502; see take_lock), taken
# before it inspects the worktree: a second run fails at once (`another approval-refresh run ... is
# working in <worktree>`), or, opted in, after waiting $ORCHESTRATE_APPROVAL_REFRESH_WAIT seconds; the kernel
# frees the lock when the holder exits, however it ends. The lock file lives in the git dir, so it
# can never be committed. Mixed rollout with a pre-#502 copy (directory lock
# `<git dir>/approval-refresh.lock`): this one waits while that directory's holder is alive and
# removes it once the holder is dead, but an older copy does not see the flock, so an older run
# started while a new one holds it can overlap. Update every copy together. Then merge origin/<base>
# in (non-interactive; its tip is read once and that SHA merged, so a fetch meanwhile cannot change
# what reset_to is; a conflict aborts the merge and fails, leaving no half-merged tree, unless a
# local edit makes `merge --abort` refuse: then it fails saying the merge is still in progress and
# what to do; a merge git refuses, e.g. over a staged edit, fails with nothing touched); snapshot
# `git status --porcelain` outside the approvals paths; check the approvals paths are still as clean
# as the dirty check saw them (else fail: another writer); run the approve command; snapshot again:
# anything else that changed fails (`worktree changed during the run`) with no `next:` line; read
# its output.
# Approve command output: a JSON list of entries on stdout, e.g.
#   [{"name": "login-screen", "status": "approved"}, {"name": "home", "status": "unchanged"}]
# Every entry must be an object with a string `name` and a string `status`; anything else fails
# (`unexpected entry shape`) and deletes nothing. `status` is `unchanged` (the approval already
# matched) or anything else (`approved`, `changed`: the command wrote a new approval). Lines before
# the list (log noise, even one starting with `[`) are skipped, and text after a complete list is
# ignored. A list cut off mid-JSON is read up to its last complete entry and reported `truncated`;
# a truncated list never removes the approvals file (the missing entries could be changed ones).
# A non-zero exit of the command, or no complete entry, fails. The approvals file is removed only
# when, physically (symlinks followed), it is a regular file inside the worktree.
# Result, one line on stdout: `<result> [truncated] #<pr>: <reason>`
#   refreshed       an entry is not `unchanged`: the command rewrote approvals
#   unchanged       nothing to commit but the base merge, or an empty list
#   stale-removed   every entry is `unchanged` (a complete list): APPROVALS_FILE was removed
#   failed          reason says why (exit 1); a failed merge is aborted, the tree is clean, unless
#                   the reason says `the merge is still in progress` (a local edit blocked the abort)
#   dry-run         with --dry-run
# It does not commit or push. After refreshed, stale-removed or a new base merge it prints the
# commands for the orchestrator on a second line, `next: git -C <worktree> add -- <approvals paths> && ... push ...`
# (never `add -A`; just `push` when only the base merge is to be pushed).
# Exit: 0 refreshed | unchanged | stale-removed | dry-run | 1 failed | 2 usage | 129 HUP | 130 INT
#       | 143 TERM (each after the rollback; no result line)
# Env: ORCHESTRATE_SCRIPTS_DIR (tests stub wt-root.sh), ORCHESTRATE_GIT_DIR, WAAAGH_WORKTREE_HOME,
# ORCHESTRATE_APPROVAL_REFRESH_WAIT (seconds to wait for the lock; default 0, refuse at once).
set -euo pipefail
# This script's directory with no subshell or dirname process: every script start pays for it (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"
orch_gh_priority normal
export GIT_TERMINAL_PROMPT=0 GIT_MERGE_AUTOEDIT=no

repo="" pr="" cmd="" repo_dir=${ORCHESTRATE_GIT_DIR:-.} dry=no
while (($#)); do
  case "$1" in
    --repo) repo=${2:-}; shift $(($# > 1 ? 2 : 1)) ;;
    --pr) pr=${2:-}; shift $(($# > 1 ? 2 : 1)) ;;
    --cmd) cmd=${2:-}; shift $(($# > 1 ? 2 : 1)) ;;
    --repo-dir) repo_dir=${2:-}; shift $(($# > 1 ? 2 : 1)) ;;
    --dry-run) dry=yes; shift ;;
    -h | --help) orch_usage; exit 0 ;;
    *) echo "approval-refresh.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done
[[ "$pr" =~ ^#?[1-9][0-9]*$ ]] || { echo "approval-refresh.sh: --pr needs a PR number" >&2; exit 2; }
pr=${pr#\#}
[[ -n "$repo_dir" ]] || { echo "approval-refresh.sh: --repo-dir needs a directory" >&2; exit 2; }
repo=$(orch_repo "$repo")
state=$(orch_state_dir "$repo")
conf="$state/approval-refresh.env"
[[ -n "$cmd" ]] || cmd=$(orch_conf_get "$conf" APPROVE_CMD)
approvals=$(orch_conf_get "$conf" APPROVALS_FILE)
adir_conf=$(orch_conf_get "$conf" APPROVALS_DIR)
adir_conf=${adir_conf%/}

truncated="" wt="" outf="" reset_to="" merge_sha="" succeeded=no rolled=no note="" afp="" afp_at=""
paths=() lpaths=()
# approvals_fp: what the approvals paths hold, as `git status` sees them, plus the content hash of
# every changed regular file. Taken when only this run could have written them: just before the dirty
# check, which proves them clean (#491; never after the base merge, by when a lane may have written
# them), and again just after the approve command exits. Checked again just before the command
# starts; a different value at rollback means another writer changed them since. A write by someone
# else while the approve command runs cannot be told apart from the command's own, and is restored
# as before; so is one between rollback's compare and its checkout (models/approval-refresh-rollback).
approvals_fp() {
  (exec 9>&-; cd "$wt" 2>/dev/null || exit 0
    git status --porcelain -uall -- "${lpaths[@]}" 2>&1
    git -c core.quotePath=false status --porcelain -z -uall -- "${lpaths[@]}" 2>/dev/null |
      while IFS= read -r -d '' e; do
        f=${e:3}
        if [[ ${#e} -gt 3 && -f "$f" && ! -L "$f" && "$f" != *$'\n'* ]]; then printf '%s\n' "$f"; fi
      done | git hash-object --no-filters --stdin-paths 2>&1) || true
}
# rollback: a run that fails after the base merge takes its own work back, and nothing else. The
# approvals paths are restored (their partial writes go), unless another writer changed them since
# the run last wrote them (approvals_fp): then they are left as they are, the run's own writes there
# included, and the failure line says so. A conflicted base merge a signal left in progress is
# aborted first (#491); when a local edit makes that abort refuse, the merge stays in progress and
# the note says so (models/approval-refresh-rollback, _conflictstuck). HEAD goes back to the commit
# the merge was made on (reset_to) only while it is still exactly the run's own merge commit (or
# already that commit): a commit made during the run stays on the branch. Never `reset --hard`:
# edits another writer made outside the approvals paths are kept (`reset --keep` refuses to
# overwrite them). TERM, INT and HUP are ignored from here on
# (the run is ending anyway; the git commands below inherit that), so a signal cannot stop the
# rollback partway; the signal traps ignore them before they exit, so a second signal cannot end the
# EXIT trap before it gets here (#491). Sets $note for the failure line.
rollback() {
  [[ -n "$reset_to" && "$succeeded" != yes && "$rolled" != yes ]] || return 0
  trap '' TERM INT HUP
  rolled=yes
  local cur pth where stuck="" ap="approvals paths restored"
  if wg rev-parse -q --verify MERGE_HEAD >/dev/null 2>&1; then wg merge --abort >/dev/null 2>&1 || true; fi
  if wg rev-parse -q --verify MERGE_HEAD >/dev/null 2>&1; then stuck="; the merge of origin/$base is still in progress in $wt (merge --abort refused: a local edit blocks it) and every rerun fails until it is aborted: save the edits git -C $wt status lists, then git -C $wt merge --abort"; fi
  cur=$(exec 9>&-; git -C "$wt" rev-parse HEAD 2>/dev/null) || return 0
  if [[ -n "$afp_at" && "$(approvals_fp)" != "$afp" ]]; then
    ap="approvals paths not restored: they changed after $afp_at (another writer?), so the run's own writes there stay too"
  else
    for pth in "${lpaths[@]}"; do
      wg checkout -q HEAD -- "$pth" >/dev/null 2>&1 || true
    done
    wg clean -fdq -- "${lpaths[@]}" >/dev/null 2>&1 || true
  fi
  if [[ "$cur" == "$reset_to" ]]; then
    note=$ap
  elif [[ "$cur" == "$merge_sha" ]]; then
    if wg reset -q --keep "$reset_to" >/dev/null 2>&1; then
      where="the PR head ${reset_to:0:9}"; [[ "$reset_to" == "$before" ]] || where="${reset_to:0:9}, the commit the base merge was made on (a commit made since the PR head stays)"
      note="worktree restored to $where; edits outside the approvals paths were left untouched"
      [[ "$ap" == "approvals paths restored" ]] || note+="; $ap"
    else
      note="could not move HEAD back (a local edit touches a file the base merge changed): the merge commit ${merge_sha:0:9} stays and every rerun fails until it is pushed (git -C $wt push origin HEAD:$head) or reset (git -C $wt reset --keep $reset_to, after stashing the local edits, not committing them: a commit made now would be reset away too); $ap"
    fi
  else
    note="HEAD moved during the run (${cur:0:9}): left alone, $ap"
  fi
  note+=$stuck
}
cleanup() {
  [[ -z "$outf" ]] || rm -f "$outf" "$outf.err" 9>&-
  rollback
}
trap cleanup EXIT
# A signal ignores all three before it exits: a second one cannot end the EXIT trap, and the rollback
# in it, partway (#491). 128 + the signal's number.
trap 'trap "" TERM INT HUP; exit 143' TERM
trap 'trap "" TERM INT HUP; exit 130' INT
trap 'trap "" TERM INT HUP; exit 129' HUP
fail() { rollback; echo "failed${truncated:+ $truncated} #$pr: $1${note:+ [$note]}"; exit 1; }
[[ -n "$cmd" ]] || fail "no approve command: pass --cmd or set APPROVE_CMD in $conf"
for pth in "$approvals" "$adir_conf"; do
  case "$pth" in
    /* | ../* | */../* | */.. | .. | . | ./ | ./.) fail "APPROVALS_FILE and APPROVALS_DIR must be paths inside the worktree: $pth" ;;
    *[*?[\\]* | :*) fail "APPROVALS_FILE and APPROVALS_DIR are literal paths: no glob characters or leading colon: $pth" ;;
  esac
done
git -C "$repo_dir" rev-parse --git-dir >/dev/null 2>&1 || fail "not a git checkout: $repo_dir"

# The lock (#502): a kernel flock(2) on the plain file <the worktree's git dir>/approval-refresh.flock,
# held on fd 9. It belongs to the open file description, so it stays held after the perl that took
# it exits, and the kernel drops it when the last copy of fd 9 closes: at exit, SIGKILL included,
# with nothing stale to judge, reclaim or tombstone, and no PID to be reused. Every child and $(...)
# run while it is held gets fd 9 closed (wg, `exec 9>&-` first in a $(...), `9>&-` on the rest),
# the approve command above all: it, or anything it leaves running in the background, never keeps
# the lock. Tried once by default (a busy lock, or a live older copy's directory, is refused at once);
# with $ORCHESTRATE_APPROVAL_REFRESH_WAIT seconds, polled every 0.1 s for that long.
# Mixed rollout: a pre-#502 copy locked with the directory <git dir>/approval-refresh.lock. Holding
# the flock, this one also waits while that directory's holder is alive (pid alive and, when a
# start file is there, the same start time; older copies write none), and removes it only when
# that holder is dead, or it has no pid file and is over 2 minutes old, after re-reading pid and
# start just before the removal. An older copy does not see the flock, so one started while a new
# run holds it can overlap (models/approval-refresh-lock, ApprovalRefreshFlock_mixed.cfg), as can
# an older copy stalled over 2 minutes between its mkdir and its pid write (_stall.cfg). Update
# every copy together.
lock_wait=${ORCHESTRATE_APPROVAL_REFRESH_WAIT:-0}
[[ "$lock_wait" =~ ^[0-9]+$ ]] || { echo "approval-refresh.sh: ORCHESTRATE_APPROVAL_REFRESH_WAIT needs seconds" >&2; exit 2; }
olddir="" old_pid=""
flock_try() { perl -MFcntl=:flock -e 'open(my $f, ">&=", 9) or exit 2; flock($f, LOCK_EX|LOCK_NB) or exit 1'; }
# git in the worktree, without the lock's fd.
wg() { git -C "$wt" "$@" 9>&-; }
# old_alive PID [START]: is an older copy's lock holder alive? START: the starttime field of
# /proc/PID/stat on Linux, else ps lstart (as main-sync.sh records it).
old_alive() {
  local st="" cur
  kill -0 "$1" 2>/dev/null || ps -p "$1" >/dev/null 2>&1 9>&- || return 1
  [[ -n "${2:-}" ]] || return 0
  if [[ -r "/proc/$1/stat" ]]; then
    { read -r st <"/proc/$1/stat"; } 2>/dev/null || return 1
    st=${st##*) }
    cur=$(exec 9>&-; awk '{ print $20; exit }' <<<"$st")
  else
    cur=$(exec 9>&-; LC_ALL=C TZ=UTC0 ps -o lstart= -p "$1" 2>/dev/null | awk 'NF { $1 = $1; print; exit }' || true)
  fi
  [[ "$cur" == "$2" ]]
}
# read_old: old_pid and old_start from the leftover directory (empty when absent).
read_old() {
  old_pid="" old_start=""
  { read -r old_pid <"$olddir/pid"; } 2>/dev/null || true
  { read -r old_start <"$olddir/start"; } 2>/dev/null || true
}
# olddir_busy: 0 while an older copy's lock directory is held (or could not be removed); a dead
# one's is removed and 1 returned.
olddir_busy() {
  local h s
  [[ -d "$olddir" ]] || return 1
  read_old; h=$old_pid s=$old_start
  if [[ -z "$h" ]]; then
    [[ -n "$(exec 9>&-; find "$olddir" -maxdepth 0 -mmin +2 2>/dev/null)" ]] || return 0
  elif [[ "$h" =~ ^[0-9]+$ ]] && old_alive "$h" "$s"; then
    return 0
  fi
  # Remove it only while it is still the directory judged: a pid written since means poll again.
  read_old
  [[ "$old_pid" == "$h" && "$old_start" == "$s" ]] || return 0
  echo "approval-refresh.sh: removing $olddir, an older copy's lock whose holder is gone" >&2
  rm -f "$olddir/pid" "$olddir/start" 9>&-
  ! rmdir "$olddir" 9>&- 2>/dev/null
}
# take_lock: the flock in WT's git dir, then no live older copy's directory; fails when that is
# not so within the wait.
take_lock() {
  local gd i frc flocked=no
  gd=$(git -C "$wt" rev-parse --absolute-git-dir) || fail "cannot read the git dir of $wt"
  olddir="$gd/approval-refresh.lock"
  { exec 9>>"$gd/approval-refresh.flock"; } 2>/dev/null || fail "cannot open $gd/approval-refresh.flock"
  for ((i = 0; i <= lock_wait * 10; i++)); do
    if [[ "$flocked" == no ]]; then
      frc=0; flock_try || frc=$?
      ((frc <= 1)) || fail "cannot lock $gd/approval-refresh.flock (perl flock exit $frc)"
      ((frc == 1)) || flocked=yes
    fi
    if [[ "$flocked" == yes ]] && ! olddir_busy; then return 0; fi
    ((i == lock_wait * 10)) || sleep 0.1 9>&-
  done
  [[ "$flocked" == yes ]] || fail "another approval-refresh run is working in $wt"
  if [[ -n "$old_pid" ]] && old_alive "$old_pid" "$old_start"; then
    fail "another approval-refresh run (pid $old_pid) is working in $wt"
  fi
  if [[ -z "$old_pid" ]]; then fail "another approval-refresh run is working in $wt (its lock $olddir has no pid yet)"; fi
  fail "$olddir, an older copy's lock whose holder is gone, could not be removed (not empty?): remove it by hand"
}

meta=$("$here/gh-read.sh" --tries 3 -- api "repos/$repo/pulls/$pr" \
  --jq '[.state, .head.ref, .base.ref, .head.sha, (.head.repo.full_name // "")] | @tsv' 2>&1) || fail "PR $pr could not be read: ${meta:0:200}"
IFS=$'\t' read -r pstate head base psha hrepo <<<"$meta"
[[ "$pstate" == open ]] || fail "PR is $pstate"
[[ -n "$head" && -n "$base" ]] || fail "PR head or base branch unreadable"
[[ "$hrepo" == "$repo" ]] || fail "the head branch is in $hrepo, not $repo: refresh it there"
[[ -n "$approvals$adir_conf" ]] || fail "set APPROVALS_FILE (and APPROVALS_DIR) in $conf: they are the only paths this run may change or stage"

# One writer per branch: a lane that owns the branch (or its worktree), or a fresh claim on the PR.
lanes_f="$state/lanes.tsv"
wt=$(git -C "$repo_dir" worktree list --porcelain | awk -v b="refs/heads/$head" '
  /^worktree / { p = substr($0, 10) } $0 == "branch " b { print p; exit }')
if [[ -f "$lanes_f" ]]; then
  # A lane that still owns the branch (its row stays active until its PR closes) may be refreshed
  # while it is idle: nothing running under its worktree (the dirty check comes with the reuse below).
  lane_wt=$(awk -F'\t' -v b="$head" -v w="$wt" '!/^#/ && NF && $NF !~ /^(done|merged|closed|abandoned)$/ && ($2 == b || (w != "" && $1 == w)) { print $1; exit }' "$lanes_f")
  if [[ -n "$lane_wt" ]]; then
    dirs=("$lane_wt"); [[ -z "$wt" || "$wt" == "$lane_wt" ]] || dirs+=("$wt")
    busy=$(proc_cwds "${dirs[@]}" | cut -f2-) || fail "lane $lane_wt: cannot check processes: spectra owner --under failed"
    [[ -z "$busy" ]] || fail "lane $lane_wt is busy: a process is working under it"
  fi
fi
claim=$(orch_run pr-claim.sh status --repo "$repo" --pr "$pr" 2>/dev/null || true)
[[ "$claim" != *"fresh=yes"* ]] || fail "PR $pr is claimed by another orchestrator ($claim)"

if [[ "$dry" == yes ]]; then
  if [[ -n "$wt" ]]; then where="reuse $wt"; else where="create $(orch_run wt-root.sh path "approval-refresh-$pr" --repo-dir "$repo_dir")"; fi
  echo "dry-run #$pr: worktree: $where; merge origin/$base into $head; run: $cmd"
  exit 0
fi

[[ -z "$approvals" ]] || { paths+=("$approvals"); lpaths+=(":(literal)$approvals"); }
[[ -z "$adir_conf" ]] || { paths+=("$adir_conf"); lpaths+=(":(literal)$adir_conf"); }
orch_git_net -C "$repo_dir" fetch -q origin "$head" "$base" 2>/dev/null || fail "git fetch origin $head $base failed"
tip=$(git -C "$repo_dir" rev-parse "origin/$head")
[[ "$tip" == "$psha" ]] || fail "origin/$head is ${tip:0:9}, not the PR head ${psha:0:9}: the PR moved, rerun"
if [[ -n "$wt" ]]; then
  take_lock
  # approvals_fp of the approvals paths before the dirty check proves them clean (see rollback).
  afp=$(approvals_fp)
  dirty=$(exec 9>&-; git -C "$wt" status --porcelain)
  if [[ -n "$dirty" ]]; then
    fail "worktree $wt has uncommitted changes: $(exec 9>&-; head -n 5 <<<"$dirty" | sed 's/^ *//' | paste -sd';' - | cut -c1-200)"
  fi
  here_sha=$(exec 9>&-; git -C "$wt" rev-parse HEAD)
  if [[ "$here_sha" != "$psha" ]]; then
    wg merge-base --is-ancestor "$here_sha" "$psha" ||
      fail "local branch has commits not on the PR: $wt is at ${here_sha:0:9}, the PR head is ${psha:0:9}"
    out=$(exec 9>&-; git -C "$wt" merge --ff-only "$psha" 2>&1) || fail "fast-forward to the PR head failed: ${out:0:200}"
  fi
else
  local_tip=$(git -C "$repo_dir" rev-parse -q --verify "refs/heads/$head" || true)
  if [[ -n "$local_tip" && "$local_tip" != "$psha" ]]; then
    git -C "$repo_dir" merge-base --is-ancestor "$local_tip" "$psha" || fail "local branch has commits not on the PR: $head is at ${local_tip:0:9}, the PR head is ${psha:0:9}"
  fi
  wt=$(orch_run wt-root.sh path "approval-refresh-$pr" --repo-dir "$repo_dir") || fail "wt-root.sh path failed"
  mkdir -p "${wt%/*}"
  out=$(git -C "$repo_dir" worktree add "$wt" -B "$head" "$psha" 2>&1) || fail "git worktree add: ${out:0:200}"
  take_lock
  afp=$(approvals_fp)   # a new worktree: clean
fi
afp_at="the dirty check"

before=$(exec 9>&-; git -C "$wt" rev-parse HEAD)
reset_to=$before
# The base tip, read once: the SHA merged and the one reset_to is judged by. origin/<base> is a ref
# every worktree shares and another script may fetch at any moment (#491).
base_tip=$(exec 9>&-; git -C "$wt" rev-parse --verify "origin/$base^{commit}") || fail "cannot read origin/$base"
if ! out=$(exec 9>&-; git -C "$wt" merge --no-edit -m "Merge remote-tracking branch 'origin/$base' into $head" "$base_tip" 2>&1); then
  # Only a merge that stopped on a conflict (MERGE_HEAD) is aborted. One git refused changed nothing,
  # and `reset --merge` there would throw away a lane's staged edit (#491).
  line=$(exec 9>&-; head -n 1 <<<"$out" | cut -c1-160)
  wg rev-parse -q --verify MERGE_HEAD >/dev/null 2>&1 || fail "merge of origin/$base refused, nothing changed: $line"
  aerr=$(exec 9>&-; git -C "$wt" merge --abort 2>&1) || fail "merge of origin/$base conflicts ($line) and merge --abort refused ($(exec 9>&-; head -n 1 <<<"$aerr" | cut -c1-120))"
  fail "merge of origin/$base conflicts (merge aborted, tree clean): $line"
fi
merge_sha=$(exec 9>&-; git -C "$wt" rev-parse HEAD)
# reset_to, where a rollback moves HEAD back to: the commit the merge was made on, the merge commit's
# first parent, so a lane commit made after `before` stays (#491); `before` after a fast-forward
# (HEAD is the base tip); the commit itself when the merge made none (already up to date), and when a
# lane commit landed between the merge and merge_sha's read (no second parent: merged=no, nothing is
# reset away; models/README.md, not modelled).
second=$(exec 9>&-; git -C "$wt" rev-parse -q --verify "$merge_sha^2" || true)
if [[ "$merge_sha" != "$before" && "$second" == "$base_tip" ]]; then reset_to=$(exec 9>&-; git -C "$wt" rev-parse "$merge_sha^1"); fi
if [[ "$second" != "$base_tip" && "$merge_sha" != "$base_tip" ]]; then reset_to=$merge_sha; fi
merged=no; [[ "$merge_sha" == "$reset_to" ]] || merged=yes

# APPROVALS_DIR must be a real directory strictly inside the worktree.
if [[ -n "$adir_conf" ]]; then
  wt_real=$(exec 9>&-; cd -P "$wt" && pwd -P)
  dreal=$(exec 9>&-; cd -P "$wt/$adir_conf" 2>/dev/null && pwd -P) || dreal=""
  if [[ -n "$dreal" && ( "$dreal" == "$wt_real" || "$dreal" != "$wt_real"/* ) ]]; then
    fail "APPROVALS_DIR $adir_conf resolves to the worktree root or outside it: refused"
  fi
fi
# Everything but the approvals paths must come out of the run as it went in.
spec=(-- .); for pth in "${paths[@]}"; do spec+=(":(exclude,literal)$pth"); done
snap_before=$(exec 9>&-; git -C "$wt" status --porcelain "${spec[@]}")
# The approvals paths must still be as the dirty check saw them: the approve command would write over
# another writer's edit there, and the rollback could not tell it from the command's own (#491).
[[ "$(approvals_fp)" == "$afp" ]] || fail "the approvals paths changed after the dirty check, before the approve command ran (another writer?)"
outf=$(exec 9>&-; mktemp "${TMPDIR:-/tmp}/approval-refresh.XXXXXX")
# The approve command (often long-lived) and anything it leaves running never get the lock's fd.
afp_at=""   # while the command runs, its writes and another writer's look the same
rc=0; (exec 9>&-; cd "$wt" && bash -c "$cmd") >"$outf" 2>"$outf.err" </dev/null || rc=$?
afp=$(approvals_fp) afp_at="the approve command exited"
((rc == 0)) || fail "approve command exit $rc: $(exec 9>&-; tail -n 1 "$outf.err" | cut -c1-160)"

snap_after=$(exec 9>&-; git -C "$wt" status --porcelain "${spec[@]}")
if [[ "$snap_after" != "$snap_before" ]]; then
  moved=$(exec 9>&-; diff <(echo "$snap_before") <(echo "$snap_after") | grep '^[<>]' | head -n 3 | tr '\n' ';' | cut -c1-200 || true)
  fail "worktree changed during the run: $moved; nothing outside the approvals paths was touched"
fi

# The list starts at the first line from which JSON begins (a log line like `[INFO] ...` does not
# count). A complete list is read whole, whatever text follows it; a cut one entry by entry with
# jq --stream, which emits each entry that closed before the cut.
list=""
while IFS=: read -r ln _; do
  cand=$(exec 9>&-; tail -n "+$ln" "$outf")
  if jq -cn --stream 'first(inputs)' <<<"$cand" >/dev/null 2>&1 9>&-; then list=$cand; break; fi
done < <(exec 9>&-; grep -n '^\[' "$outf" || true)
[[ -n "$list" ]] || fail "approve command printed no JSON list"
arr=$(exec 9>&-; jq -cn 'first(inputs | select(type == "array"))' <<<"$list" 2>/dev/null || true)
if [[ -n "$arr" ]]; then
  entries=$(exec 9>&-; jq -c '.[]' <<<"$arr")
else
  entries=$(exec 9>&-; jq -cn --stream 'fromstream(1 | truncate_stream(inputs))' <<<"$list" 2>/dev/null || true)
  truncated=truncated
fi
total=$(exec 9>&-; grep -c . <<<"$entries" || true)
if [[ -n "$truncated" && "$total" -eq 0 ]]; then fail "the list was cut before its first complete entry"; fi
bad=$(exec 9>&-; jq -r 'select((type == "object" and (.name | type) == "string" and (.status | type) == "string") | not) | 1' <<<"$entries" | grep -c . || true)
((bad == 0)) || fail "unexpected entry shape: $bad of $total entries are not {\"name\": string, \"status\": string}"
changed=$(exec 9>&-; jq -r 'select(.status != "unchanged") | 1' <<<"$entries" | grep -c . || true)

# What `next:` stages: the approvals paths only, never everything.
make_next() {
  local msg=$1 q="" pth
  for pth in "${paths[@]}"; do q+=" $(exec 9>&-; printf '%q' "$pth")"; done
  if [[ -n "$(exec 9>&-; git -C "$wt" status --porcelain -- "${lpaths[@]}")" ]]; then
    next="git --literal-pathspecs -C $wt add --$q && git --literal-pathspecs -C $wt commit -m '$msg' --$q && git -C $wt push origin HEAD:$head"
  elif [[ "$merged" == yes ]]; then
    next="git -C $wt push origin HEAD:$head"
  fi
}
next=""
if ((changed > 0)); then
  result=refreshed reason="$changed of $total entries rewritten"
elif [[ -n "$truncated" ]]; then
  result=unchanged reason="all $total complete entries unchanged, list truncated: the approvals file is kept"
elif ((total == 0)); then
  result=unchanged reason="empty list"
else
  if [[ -z "$approvals" ]]; then
    result=unchanged reason="all $total entries unchanged (only APPROVALS_DIR is set: no approvals file to remove)"
  # Physically (symlinks followed) a regular file inside the worktree, or nothing is deleted.
  else
  wt_real=$(exec 9>&-; cd -P "$wt" && pwd -P)
  adir=$(exec 9>&-; cd -P "$wt/${approvals%/*}" 2>/dev/null && pwd -P) || adir=""
  [[ "$approvals" == */* ]] || adir=$wt_real
  if [[ -z "$adir" && ! -e "$wt/$approvals" && ! -L "$wt/$approvals" ]]; then
    result=unchanged reason="all $total entries unchanged; $approvals is already absent"
  elif [[ -z "$adir" || ( "$adir" != "$wt_real" && "$adir" != "$wt_real"/* ) ]]; then
    fail "APPROVALS_FILE $approvals resolves outside the worktree: nothing removed"
  elif [[ -L "$adir/${approvals##*/}" || -d "$adir/${approvals##*/}" ]]; then
    fail "APPROVALS_FILE $approvals is a symlink or directory, not a regular file: nothing removed"
  elif [[ -f "$adir/${approvals##*/}" ]]; then
    rm -f -- "${adir:?}/${approvals##*/}" 9>&-
    afp=$(approvals_fp)   # the run's own removal
    result=stale-removed reason="all $total entries unchanged: removed $approvals"
    make_next "Remove stale approvals after merging $base"
  else
    result=unchanged reason="all $total entries unchanged; $approvals is already absent"
  fi
  fi
fi
[[ "$result" != refreshed ]] || make_next "Refresh approvals after merging $base"
[[ "$result" != unchanged ]] || make_next "Refresh approvals after merging $base"
if [[ -n "$adir_conf" ]]; then
  stray=$(exec 9>&-; git -C "$wt" status --porcelain -uall -- ":(literal)$adir_conf" | awk '{ print substr($0, 4) }')
  if [[ -n "$stray" ]]; then
    n=$(exec 9>&-; grep -c . <<<"$stray")
    more=""; if ((n > 5)); then more=", ..."; fi
    names=$(exec 9>&-; head -n 5 <<<"$stray" | paste -sd, - | sed 's/,/, /g')
    reason+=" [$adir_conf: $n changed: $names$more]"
  fi
fi
succeeded=yes
echo "$result${truncated:+ $truncated} #$pr: $reason"
[[ -z "$next" ]] || echo "next: $next"
