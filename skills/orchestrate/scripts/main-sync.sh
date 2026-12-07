#!/usr/bin/env bash
# Fast-forward the owner's main checkout after a merge (#446), so local runs do not use stale code.
#
# Usage: main-sync.sh --repo-dir DIR [--remote origin] [--branch B] [--wait SECONDS]
#   --repo-dir  the main checkout (required)
#   --remote    the remote to fetch and fast-forward from (default origin)
#   --branch    the default branch (default: the remote's HEAD as last fetched, else main, else master)
#   --wait      how long to wait for the lock another main-sync.sh holds (default 60)
# Steps, under a lock (<git dir>/main-sync.lock, a directory holding the holder's `pid` and its
# process `start` time; stale only when that PID is dead or now has another start time, i.e. was
# reused; reclaimed under a `<lock>.reclaim` mutex), so two
# merges finishing together do not race:
# skip when the checkout is on another branch or detached, or has tracked changes; `git fetch` of
# the branch (never asks for a password or ssh passphrase: GIT_TERMINAL_PROMPT=0, ssh BatchMode,
# and stopped after ORCHESTRATE_FETCH_TIMEOUT seconds, default 60); `git merge --ff-only
# <remote>/<branch>`. Never reset, checkout -f, stash or delete.
# Local files the fast-forward would overwrite (paths the new commits add or modify that exist here
# untracked or ignored, a file in place of a local dir, or a path below a local file; git itself
# overwrites ignored files without a word) are checked first, in one NUL-safe pass over
# `git diff -z` and `git ls-files -z --others --directory`:
# when every one lies under a known build dir (build/, .gradle/, target/, DerivedData/ or
# node_modules/, at any depth, that git tracks nothing in), those dirs are moved aside to
# <state dir>/main-sync/<timestamp>/<path> and the moves are reported; when any other path is in
# the way, nothing is moved and nothing is merged (exit 3, up to 5 paths named).
# Output: one line, `main-sync: <what happened>`. A skip is not a failure.
# Exit: 0 fast-forwarded, already up to date, or skipped (dirty / other branch / detached)
#       | 2 usage | 3 fetch or fast-forward failed (diverged, blocked by other files, no remote, a move failed)
#       | 4 the lock was not free within --wait
set -euo pipefail
# This script's directory with no subshell or dirname process: every script start pays for it (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"

dir="" remote=origin branch="" wait_s=60
while (($#)); do
  case "$1" in
    --repo-dir) dir=${2:-}; shift $(($# > 1 ? 2 : 1)) ;;
    --remote) remote=${2:-}; shift $(($# > 1 ? 2 : 1)) ;;
    --branch) branch=${2:-}; shift $(($# > 1 ? 2 : 1)) ;;
    --wait) wait_s=${2:-}; shift $(($# > 1 ? 2 : 1)) ;;
    -h | --help) orch_usage; exit 0 ;;
    *) echo "main-sync.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done
[[ -n "$dir" ]] || { orch_usage >&2; exit 2; }
[[ "$wait_s" =~ ^[0-9]+$ ]] || { echo "main-sync.sh: --wait needs seconds" >&2; exit 2; }
[[ -n "$remote" ]] || { echo "main-sync.sh: --remote is empty" >&2; exit 2; }
git -C "$dir" rev-parse --git-dir >/dev/null 2>&1 || { echo "main-sync.sh: $dir is not a git checkout" >&2; exit 2; }
g() { git -C "$dir" "$@"; }

if [[ -z "$branch" ]]; then
  branch=$(g symbolic-ref --quiet --short "refs/remotes/$remote/HEAD" 2>/dev/null || true)
  branch=${branch#"$remote/"}
fi
if [[ -z "$branch" ]]; then
  for b in main master; do
    if g rev-parse -q --verify "refs/remotes/$remote/$b" >/dev/null 2>&1; then branch=$b; break; fi
  done
fi
[[ -n "$branch" ]] || { echo "main-sync: no default branch known for $remote; pass --branch" ; exit 3; }

gitdir=$(g rev-parse --path-format=absolute --git-common-dir 2>/dev/null || g rev-parse --git-common-dir)
[[ "$gitdir" == /* ]] || gitdir=$dir/$gitdir
lock="$gitdir/main-sync.lock"
# The lock is a directory with the holder's `pid` and `start` (lstart_of) files. A lock is stale when
# its PID is dead or alive with another start time (PID reused); one with no pid file yet is its
# creator's first moments, stale only when over a minute old (the creator died between mkdir and
# write). Reclaiming: only the waiter that creates the mutex <lock>.reclaim may; under it the lock
# is judged again and removed (pid and start files, then rmdir) only if still stale, then the mutex
# goes (rmdir; one over 30 s old is abandoned and removed with rmdir alone). Every waiter, the
# reclaimer included, then races on a plain mkdir of the lock, so a lock made after the check is
# never touched.
# A process's start time, stable across calls: on Linux the starttime field of /proc/PID/stat (ps
# derives lstart from uptime there, and it can move by a second between calls); elsewhere ps lstart.
lstart_of() {
  local st
  if [[ -r "/proc/$1/stat" ]]; then
    st=$(cat "/proc/$1/stat" 2>/dev/null) || return 0
    st=${st##*) }
    awk '{ print $20; exit }' <<<"$st"
    return 0
  fi
  LC_ALL=C TZ=UTC0 ps -o lstart= -p "$1" 2>/dev/null | awk 'NF { $1 = $1; print; exit }' || true
}
lock_stale() {
  local h s cur
  [[ -d "$lock" ]] || return 1
  h=$(cat "$lock/pid" 2>/dev/null || true)
  if [[ -z "$h" ]]; then [[ -n "$(find "$lock" -maxdepth 0 -mmin +1 2>/dev/null)" ]]; return; fi
  [[ "$h" =~ ^[0-9]+$ ]] || return 0
  cur=$(lstart_of "$h")
  [[ -n "$cur" ]] || return 0
  s=$(cat "$lock/start" 2>/dev/null || true)
  [[ -z "$s" || "$cur" == "$s" ]] || return 0
  return 1
}
own_start=$(lstart_of "$$")
got=no
for ((i = 0; i <= wait_s * 10; i++)); do
  if mkdir "$lock" 2>/dev/null; then
    printf '%s\n' "$$" >"$lock/pid"; printf '%s\n' "$own_start" >"$lock/start"
    got=yes; break
  fi
  if lock_stale; then
    if mkdir "$lock.reclaim" 2>/dev/null; then
      if lock_stale; then rm -f "$lock/pid" "$lock/start"; rmdir "$lock" 2>/dev/null || true; fi
      rmdir "$lock.reclaim" 2>/dev/null || true
    else
      m=$(stat -c %Y "$lock.reclaim" 2>/dev/null || stat -f %m "$lock.reclaim" 2>/dev/null || true)
      if [[ "$m" =~ ^[0-9]+$ ]] && (($(date +%s) - m > 30)); then rmdir "$lock.reclaim" 2>/dev/null || true; fi
      sleep 0.05
    fi
    continue
  fi
  ((i == wait_s * 10)) || sleep 0.1
done
[[ "$got" == yes ]] || { echo "main-sync: another main-sync holds the lock (waited ${wait_s}s); not synced"; exit 4; }
trap '[[ "$(cat "$lock/pid" 2>/dev/null || true)" != "$$" ]] || { rm -f "$lock/pid" "$lock/start"; rmdir "$lock" 2>/dev/null || true; }' EXIT

cur=$(g symbolic-ref --quiet --short HEAD 2>/dev/null || true)
[[ -n "$cur" ]] || { echo "main-sync: skipped, $dir has a detached HEAD"; exit 0; }
[[ "$cur" == "$branch" ]] || { echo "main-sync: skipped, $dir is on $cur, not $branch"; exit 0; }
[[ -z "$(g status --porcelain --untracked-files=no 2>/dev/null)" ]] || { echo "main-sync: skipped, $dir has uncommitted changes to tracked files"; exit 0; }

# Nothing here may wait for a person: no password prompt, no ssh passphrase or host-key question.
export GIT_TERMINAL_PROMPT=0
export GIT_SSH_COMMAND=${GIT_SSH_COMMAND:-ssh -o BatchMode=yes -o ConnectTimeout=20}
fetch_s=${ORCHESTRATE_FETCH_TIMEOUT:-60}
frc=0
fout=$(orch_timeout "$fetch_s" git -C "$dir" fetch -q "$remote" "+refs/heads/$branch:refs/remotes/$remote/$branch" 2>&1 </dev/null) || frc=$?
if ((frc == 124)); then echo "main-sync: fetch of $remote/$branch timed out after ${fetch_s}s"; exit 3; fi
((frc == 0)) || { echo "main-sync: fetch of $remote/$branch failed: $(head -n 1 <<<"$fout")"; exit 3; }
ref="refs/remotes/$remote/$branch"
if g merge-base --is-ancestor "$ref" HEAD 2>/dev/null; then echo "main-sync: $branch already up to date with $remote/$branch"; exit 0; fi
from=$(g rev-parse --short HEAD)

# Local files in the fast-forward's way, in one pass: the paths the new commits add or modify
# (diff -z) against every local path git does not track (ls-files -z --others, untracked and
# ignored alike, an untracked dir as one `dir/` entry). A collision: the same path; an upstream file
# where a local dir is; an upstream path below a local file; an upstream path below a collapsed
# local dir that holds that very file (checked on disk).
# Both lists are read once, NUL-separated (macOS awk cannot split on NUL, so bash does the lookups
# with associative arrays: no process per path).
declare -A local_=() dirs_=()
while IFS= read -r -d '' l; do
  [[ -n "$l" ]] || continue
  local_[$l]=1
  q=${l%/}
  while [[ "$q" == */* ]]; do q=${q%/*}; dirs_[$q]=1; done
  dirs_[${l%/}]=1
done < <(git -C "$dir" ls-files -z --others --directory)
blockers=()
while IFS= read -r -d '' p; do
  [[ -n "$p" ]] || continue
  if [[ -n "${local_[$p]:-}" || -n "${local_[$p/]:-}" || -n "${dirs_[$p]:-}" ]]; then blockers+=("$p"); continue; fi
  q=$p
  while [[ "$q" == */* ]]; do
    q=${q%/*}
    if [[ -n "${local_[$q]:-}" ]]; then blockers+=("$q"); break; fi
    if [[ -n "${local_[$q/]:-}" ]]; then
      # Below a collapsed local dir: in the way only when that very file exists there.
      if [[ -e "$dir/$p" || -L "$dir/$p" ]]; then blockers+=("$p"); fi
      break
    fi
  done
done < <(git -C "$dir" diff -z --name-only --no-renames --diff-filter=AMT HEAD "$ref")

known() { case "$1" in build | .gradle | target | DerivedData | node_modules) return 0 ;; *) return 1 ;; esac; }
todo=() other=() nother=0
for p in ${blockers[@]+"${blockers[@]}"}; do
  # The shortest prefix of the blocking path that ends in a known build dir name, with nothing
  # tracked under it (whole path components, never a substring).
  pre="" acc=""
  IFS=/ read -ra parts <<<"$p"
  for c in "${parts[@]}"; do
    acc=${acc:+$acc/}$c
    if known "$c"; then pre=$acc; break; fi
  done
  if [[ -n "$pre" && "$pre" != *$'\n'* && -z "$(g ls-files -z -- "$pre")" ]]; then
    todo+=("$pre")
  else
    nother=$((nother + 1))
    ((nother > 5)) || other+=("$(printf '%q' "$p")")
  fi
done
if ((nother > 0)); then
  list=$(IFS=,; printf '%s' "${other[*]}"); list=${list//,/, }
  more=""; ((nother <= 5)) || more=" (and $((nother - 5)) more)"
  echo "main-sync: not fast-forwarding $branch: local untracked or ignored files would be overwritten: $list$more; nothing moved"
  exit 3
fi

moved=() aside=""
if ((${#todo[@]})); then
  aside="$(orch_state_root)/main-sync/$(date +%Y%m%d-%H%M%S)-$$"
  for pre in "${todo[@]}"; do
    # A path under another one to move goes with it; a repeated one moves once.
    skip=no
    for q in "${todo[@]}"; do [[ "$pre" == "$q"/* ]] && skip=yes; done
    for q in ${moved[@]+"${moved[@]}"}; do [[ "$pre" == "$q" ]] && skip=yes; done
    [[ "$skip" == no && ( -e "$dir/$pre" || -L "$dir/$pre" ) ]] || continue
    if ! err=$(mkdir -p "$aside/$(dirname -- "$pre")" 2>&1 && mv -- "$dir/$pre" "$aside/$pre" 2>&1); then
      echo "main-sync: could not move $pre aside to $aside: ${err%%$'\n'*}${moved[0]:+; already moved there: ${moved[*]}}; not fast-forwarded"
      exit 3
    fi
    moved+=("$pre")
  done
fi
mout=$(g merge --ff-only -q "$ref" 2>&1) && mrc=0 || mrc=$?
if ((mrc != 0)); then
  echo "main-sync: cannot fast-forward $branch to $remote/$branch: $(head -n 1 <<<"$mout")${moved[0]:+; moved aside to $aside: ${moved[*]}}"
  exit 3
fi
msg="main-sync: fast-forwarded $branch $from..$(g rev-parse --short HEAD) from $remote/$branch"
[[ -z "${moved[0]:-}" ]] || msg+="; moved untracked ${moved[*]} aside to $aside"
echo "$msg"
