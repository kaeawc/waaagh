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
#   APPROVAL_CHECK=...   the gate's check name; merge-pass.sh lists a PR whose only failing check
#                        is this one as a `refresh` row instead of leaving it blocked
# Steps: read the PR (head branch, head SHA, base); fetch; refuse a branch some other writer owns
# (an active row for the branch or its worktree in <state dir>/lanes.tsv, or a fresh pr-claim.sh claim
# on the PR: one writer per branch); reuse the worktree already checked out on the head branch
# (`git worktree list --porcelain`; it must be clean and at exactly the PR head SHA), else create one at
# `wt-root.sh path approval-refresh-<N>`: never a second one for the same branch. A local branch with
# commits that are not on the PR fails (`local branch has commits not on the PR`) and nothing changes.
# A worktree this script creates is registered as a lane (lane-claim.sh add --agent approval-refresh,
# with the placeholder file .approval-refresh/pr-<N>, so it matches no open PR's files) and set to
# `done` when the run ends. Then merge origin/<base> in (non-interactive; a conflict aborts the merge
# and fails, leaving no half-merged tree); run the approve command; read its output.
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
#   failed          reason says why (exit 1); a failed merge is aborted, the tree is clean
#   dry-run         with --dry-run
# It does not commit or push. After refreshed, stale-removed or a new base merge it prints the
# commands for the orchestrator on a second line, `next: git -C <worktree> add -A && ... push ...`.
# Exit: 0 refreshed | unchanged | stale-removed | dry-run | 1 failed | 2 usage
# Env: ORCHESTRATE_SCRIPTS_DIR (tests stub wt-root.sh), ORCHESTRATE_GIT_DIR, WAAAGH_WORKTREE_HOME.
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

truncated="" created=no wt="" outf=""
# A worktree this run registered as a lane is marked done however the run ends.
cleanup() {
  [[ -z "$outf" ]] || rm -f "$outf" "$outf.err"
  [[ "$created" != yes ]] || orch_run lane-claim.sh set --repo "$repo" --worktree "$wt" --status "done" >/dev/null 2>&1 || true
}
trap cleanup EXIT
fail() { echo "failed${truncated:+ $truncated} #$pr: $1"; exit 1; }
[[ -n "$cmd" ]] || fail "no approve command: pass --cmd or set APPROVE_CMD in $conf"
case "$approvals" in /* | ../* | */../* | */.. | ..) fail "APPROVALS_FILE must be a path inside the worktree: $approvals" ;; esac
git -C "$repo_dir" rev-parse --git-dir >/dev/null 2>&1 || fail "not a git checkout: $repo_dir"

meta=$("$here/gh-read.sh" --tries 3 -- api "repos/$repo/pulls/$pr" \
  --jq '[.state, .head.ref, .base.ref, .head.sha, (.head.repo.full_name // "")] | @tsv' 2>&1) || fail "PR $pr could not be read: ${meta:0:200}"
IFS=$'\t' read -r pstate head base psha hrepo <<<"$meta"
[[ "$pstate" == open ]] || fail "PR is $pstate"
[[ -n "$head" && -n "$base" ]] || fail "PR head or base branch unreadable"
[[ "$hrepo" == "$repo" ]] || fail "the head branch is in $hrepo, not $repo: refresh it there"

# One writer per branch: a lane that owns the branch (or its worktree), or a fresh claim on the PR.
lanes_f="$state/lanes.tsv"
wt=$(git -C "$repo_dir" worktree list --porcelain | awk -v b="refs/heads/$head" '
  /^worktree / { p = substr($0, 10) } $0 == "branch " b { print p; exit }')
if [[ -f "$lanes_f" ]]; then
  owner=$(awk -F'\t' -v b="$head" -v w="$wt" '!/^#/ && NF && $NF !~ /^(done|merged|closed|abandoned)$/ && ($2 == b || (w != "" && $1 == w)) { print $5; exit }' "$lanes_f")
  [[ -z "$owner" ]] || fail "branch $head belongs to an active lane (agent $owner, $lanes_f): not touching it"
fi
claim=$(orch_run pr-claim.sh status --repo "$repo" --pr "$pr" 2>/dev/null || true)
[[ "$claim" != *"fresh=yes"* ]] || fail "PR $pr is claimed by another orchestrator ($claim)"

if [[ "$dry" == yes ]]; then
  if [[ -n "$wt" ]]; then where="reuse $wt"; else where="create $(orch_run wt-root.sh path "approval-refresh-$pr" --repo-dir "$repo_dir")"; fi
  echo "dry-run #$pr: worktree: $where; merge origin/$base into $head; run: $cmd"
  exit 0
fi

git -C "$repo_dir" fetch -q origin "$head" "$base" 2>/dev/null || fail "git fetch origin $head $base failed"
tip=$(git -C "$repo_dir" rev-parse "origin/$head")
[[ "$tip" == "$psha" ]] || fail "origin/$head is ${tip:0:9}, not the PR head ${psha:0:9}: the PR moved, rerun"
if [[ -n "$wt" ]]; then
  [[ -z "$(git -C "$wt" status --porcelain)" ]] || fail "worktree $wt has uncommitted changes"
  [[ "$(git -C "$wt" rev-parse HEAD)" == "$psha" ]] || fail "local branch has commits not on the PR (or trails it): $wt is at $(git -C "$wt" rev-parse --short HEAD), the PR head is ${psha:0:9}"
else
  local_tip=$(git -C "$repo_dir" rev-parse -q --verify "refs/heads/$head" || true)
  if [[ -n "$local_tip" && "$local_tip" != "$psha" ]]; then
    git -C "$repo_dir" merge-base --is-ancestor "$local_tip" "$psha" || fail "local branch has commits not on the PR: $head is at ${local_tip:0:9}, the PR head is ${psha:0:9}"
  fi
  wt=$(orch_run wt-root.sh path "approval-refresh-$pr" --repo-dir "$repo_dir") || fail "wt-root.sh path failed"
  mkdir -p "${wt%/*}"
  out=$(git -C "$repo_dir" worktree add "$wt" -B "$head" "$psha" 2>&1) || fail "git worktree add: ${out:0:200}"
  created=yes
  if ! out=$(orch_run lane-claim.sh add --repo "$repo" --worktree "$wt" --branch "$head" --files ".approval-refresh/pr-$pr" --agent approval-refresh 2>&1); then
    git -C "$repo_dir" worktree remove --force "$wt" >/dev/null 2>&1 || true
    fail "could not register the worktree as a lane: ${out:0:200}"
  fi
fi

before=$(git -C "$wt" rev-parse HEAD)
if ! out=$(git -C "$wt" merge --no-edit "origin/$base" 2>&1); then
  git -C "$wt" merge --abort >/dev/null 2>&1 || git -C "$wt" reset --merge >/dev/null 2>&1 || true
  fail "merge of origin/$base conflicts (merge aborted, tree clean): $(head -n 1 <<<"$out" | cut -c1-160)"
fi
merged=no; [[ "$(git -C "$wt" rev-parse HEAD)" == "$before" ]] || merged=yes

outf=$(mktemp "${TMPDIR:-/tmp}/approval-refresh.XXXXXX")
rc=0; (cd "$wt" && bash -c "$cmd") >"$outf" 2>"$outf.err" </dev/null || rc=$?
((rc == 0)) || fail "approve command exit $rc: $(tail -n 1 "$outf.err" | cut -c1-160)"

# The list starts at the first line from which JSON begins (a log line like `[INFO] ...` does not
# count). A complete list is read whole, whatever text follows it; a cut one entry by entry with
# jq --stream, which emits each entry that closed before the cut.
list=""
while IFS=: read -r ln _; do
  cand=$(tail -n "+$ln" "$outf")
  if jq -cn --stream 'first(inputs)' <<<"$cand" >/dev/null 2>&1; then list=$cand; break; fi
done < <(grep -n '^\[' "$outf" || true)
[[ -n "$list" ]] || fail "approve command printed no JSON list"
arr=$(jq -cn 'first(inputs | select(type == "array"))' <<<"$list" 2>/dev/null || true)
if [[ -n "$arr" ]]; then
  entries=$(jq -c '.[]' <<<"$arr")
else
  entries=$(jq -cn --stream 'fromstream(1 | truncate_stream(inputs))' <<<"$list" 2>/dev/null || true)
  truncated=truncated
fi
total=$(grep -c . <<<"$entries" || true)
if [[ -n "$truncated" && "$total" -eq 0 ]]; then fail "the list was cut before its first complete entry"; fi
bad=$(jq -r 'select((type == "object" and (.name | type) == "string" and (.status | type) == "string") | not) | 1' <<<"$entries" | grep -c . || true)
((bad == 0)) || fail "unexpected entry shape: $bad of $total entries are not {\"name\": string, \"status\": string}"
changed=$(jq -r 'select(.status != "unchanged") | 1' <<<"$entries" | grep -c . || true)

next=""
if [[ "$merged" == yes || "$changed" -gt 0 ]]; then
  next="git -C $wt add -A && git -C $wt commit -m 'Refresh approvals after merging $base' && git -C $wt push origin HEAD:$head"
fi
if ((changed > 0)); then
  result=refreshed reason="$changed of $total entries rewritten"
elif [[ -n "$truncated" ]]; then
  result=unchanged reason="all $total complete entries unchanged, list truncated: the approvals file is kept"
elif ((total == 0)); then
  result=unchanged reason="empty list"
else
  [[ -n "$approvals" ]] || fail "every entry is unchanged but APPROVALS_FILE is not set in $conf: remove the stale approvals file by hand"
  # Physically (symlinks followed) a regular file inside the worktree, or nothing is deleted.
  wt_real=$(cd -P "$wt" && pwd -P)
  adir=$(cd -P "$wt/${approvals%/*}" 2>/dev/null && pwd -P) || adir=""
  [[ "$approvals" == */* ]] || adir=$wt_real
  if [[ -z "$adir" && ! -e "$wt/$approvals" && ! -L "$wt/$approvals" ]]; then
    result=unchanged reason="all $total entries unchanged; $approvals is already absent"
  elif [[ -z "$adir" || ( "$adir" != "$wt_real" && "$adir" != "$wt_real"/* ) ]]; then
    fail "APPROVALS_FILE $approvals resolves outside the worktree: nothing removed"
  elif [[ -L "$adir/${approvals##*/}" || -d "$adir/${approvals##*/}" ]]; then
    fail "APPROVALS_FILE $approvals is a symlink or directory, not a regular file: nothing removed"
  elif [[ -f "$adir/${approvals##*/}" ]]; then
    rm -f -- "${adir:?}/${approvals##*/}"
    result=stale-removed reason="all $total entries unchanged: removed $approvals"
    next="git -C $wt add -A && git -C $wt commit -m 'Remove stale approvals after merging $base' && git -C $wt push origin HEAD:$head"
  else
    result=unchanged reason="all $total entries unchanged; $approvals is already absent"
  fi
fi
echo "$result${truncated:+ $truncated} #$pr: $reason"
[[ -z "$next" ]] || echo "next: $next"
