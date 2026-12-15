#!/usr/bin/env bash
# Fast-forward the owner's main checkout after a merge (#446), so local runs do not use stale code.
#
# Usage: main-sync.sh --repo-dir DIR [--remote origin] [--branch B] [--wait SECONDS]
#   --repo-dir  the main checkout (required)
#   --remote    the remote to fetch and fast-forward from (default origin)
#   --branch    the default branch (default: the remote's HEAD as last fetched, else main, else master)
#   --wait      how long to wait for the lock another main-sync.sh holds (default 60)
# Steps, under a lock (a kernel flock on the file <git dir>/main-sync.flock, freed by the kernel when
# the holder exits however it ends), so two merges finishing together do not race:
# skip when the checkout is on another branch or detached, or has tracked changes; `git fetch` of
# the branch (never asks for a password or ssh passphrase: GIT_TERMINAL_PROMPT=0, ssh BatchMode,
# and stopped after ORCHESTRATE_FETCH_TIMEOUT seconds, default 60, 0 = no limit, through
# orch_git_net, which also reads the state dir's git-net.env); `git merge --ff-only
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
#       | 4 the lock was not free within --wait (or could not be taken)
# Mixed rollout with a pre-#475 copy (directory lock <git dir>/main-sync.lock): this one waits for a
# live old holder and removes a dead one's lock, but an old copy does not see this one's flock, so
# an old run started while a new one holds it can overlap. Update every copy together.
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
g() { git -C "$dir" "$@" 9>&-; }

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
flock="$gitdir/main-sync.flock" olddir="$gitdir/main-sync.lock"
# The lock is a kernel flock(2) on the plain file <git dir>/main-sync.flock, held on fd 9 (#475). It
# belongs to the open file description, so it stays held after the perl that took it exits, and the
# kernel drops it when the last copy of fd 9 closes: at exit, SIGKILL included, with nothing stale
# to judge or reclaim. Every child and $(...) subshell that runs while it is held gets fd 9 closed
# (git via g, the fetch and its watchdog, the merge, the moves), so none keeps the lock (#476).
# Polled every 0.1 s until --wait.
# Mixed rollout: an older main-sync.sh locked with the directory <git dir>/main-sync.lock. Holding
# the flock, this one also waits while that directory's holder is alive (pid alive and, when a
# start file is there, the same start time), and removes it only when that holder is dead, or it
# has no pid file and is over 2 minutes old. An older copy does not see the flock, so one started
# while a new one holds it can overlap: update every copy together.
flock_try() { perl -MFcntl=:flock -e 'open(my $f, ">&=", 9) or exit 2; flock($f, LOCK_EX|LOCK_NB) or exit 1'; }
# old_alive PID [START]: is an older main-sync's lock holder alive? START is its lstart_of value:
# the starttime field of /proc/PID/stat on Linux, else ps lstart.
old_alive() {
  local st cur
  kill -0 "$1" 2>/dev/null || ps -p "$1" >/dev/null 2>&1 || return 1
  [[ -n "${2:-}" ]] || return 0
  if [[ -r "/proc/$1/stat" ]]; then
    st=$(cat "/proc/$1/stat" 2>/dev/null) || return 1
    st=${st##*) }
    cur=$(awk '{ print $20; exit }' <<<"$st")
  else
    cur=$(LC_ALL=C TZ=UTC0 ps -o lstart= -p "$1" 2>/dev/null | awk 'NF { $1 = $1; print; exit }' || true)
  fi
  [[ "$cur" == "$2" ]]
}
# olddir_busy: 0 while an older main-sync's lock directory is held; a dead one is removed.
olddir_busy() {
  local h s
  [[ -d "$olddir" ]] || return 1
  h=$(cat "$olddir/pid" 2>/dev/null || true)
  s=$(cat "$olddir/start" 2>/dev/null || true)
  if [[ -z "$h" ]]; then
    [[ -n "$(find "$olddir" -maxdepth 0 -mmin +2 2>/dev/null)" ]] || return 0
  elif [[ "$h" =~ ^[0-9]+$ ]] && old_alive "$h" "$s"; then
    return 0
  fi
  echo "main-sync: removing $olddir, an older main-sync's lock whose holder is gone" >&2
  rm -f "$olddir/pid" "$olddir/start" "$olddir/token"
  ! rmdir "$olddir" 2>/dev/null
}
{ exec 9>>"$flock"; } 2>/dev/null || { echo "main-sync: cannot open $flock; not synced"; exit 4; }
got=no flocked=no
for ((i = 0; i <= wait_s * 10; i++)); do
  if [[ "$flocked" == no ]]; then
    frc=0; flock_try || frc=$?
    ((frc <= 1)) || { echo "main-sync: cannot lock $flock (perl flock exit $frc); not synced"; exit 4; }
    ((frc == 1)) || flocked=yes
  fi
  if [[ "$flocked" == yes ]] && ! olddir_busy; then got=yes; break; fi
  # Test-only (#489): the model's failed Try; a test holds a waiter here to replay a trace.
  orch_pause main-sync.busy
  ((i == wait_s * 10)) || sleep 0.1
done
[[ "$got" == yes ]] || { echo "main-sync: another main-sync holds the lock (waited ${wait_s}s); not synced"; exit 4; }
# Test-only (#489): the model's Try into "cs"; the lock is held here (kill -9 here is Die).
orch_pause main-sync.locked

cur=$(exec 9>&-; g symbolic-ref --quiet --short HEAD 2>/dev/null || true)
[[ -n "$cur" ]] || { echo "main-sync: skipped, $dir has a detached HEAD"; exit 0; }
[[ "$cur" == "$branch" ]] || { echo "main-sync: skipped, $dir is on $cur, not $branch"; exit 0; }
[[ -z "$(exec 9>&-; g status --porcelain --untracked-files=no 2>/dev/null)" ]] || { echo "main-sync: skipped, $dir has uncommitted changes to tracked files"; exit 0; }

# Nothing here may wait for a person: no password prompt, no ssh passphrase or host-key question.
export GIT_TERMINAL_PROMPT=0
# shellcheck disable=SC2031  # the change orch_git_net makes in its subshell is meant to stay there
export GIT_SSH_COMMAND=${GIT_SSH_COMMAND:-ssh -o BatchMode=yes -o ConnectTimeout=20}
fetch_s=${ORCHESTRATE_FETCH_TIMEOUT:-60}
frc=0
# exec 9>&- first: the $(...) subshell itself would otherwise hold the lock as long as the fetch runs.
# orch_git_net's own time limit is the fetch limit (one timer, no nested orch_timeout); 124 on expiry.
fout=$(exec 9>&-; ORCHESTRATE_GIT_NET_TIMEOUT=$fetch_s orch_git_net -C "$dir" fetch -q "$remote" "+refs/heads/$branch:refs/remotes/$remote/$branch" 2>&1 </dev/null) || frc=$?
if ((frc == 124)); then echo "main-sync: fetch of $remote/$branch timed out after ${fetch_s}s"; exit 3; fi
((frc == 0)) || { echo "main-sync: fetch of $remote/$branch failed: $(head -n 1 <<<"$fout")"; exit 3; }
ref="refs/remotes/$remote/$branch"
if g merge-base --is-ancestor "$ref" HEAD 2>/dev/null; then echo "main-sync: $branch already up to date with $remote/$branch"; exit 0; fi
from=$(exec 9>&-; g rev-parse --short HEAD)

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
done < <(g ls-files -z --others --directory)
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
done < <(g diff -z --name-only --no-renames --diff-filter=AMT HEAD "$ref")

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
  if [[ -n "$pre" && "$pre" != *$'\n'* && -z "$(exec 9>&-; g ls-files -z -- "$pre")" ]]; then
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
  aside="$(exec 9>&-; orch_state_root)/main-sync/$(date +%Y%m%d-%H%M%S)-$$"
  for pre in "${todo[@]}"; do
    # A path under another one to move goes with it; a repeated one moves once.
    skip=no
    for q in "${todo[@]}"; do [[ "$pre" == "$q"/* ]] && skip=yes; done
    for q in ${moved[@]+"${moved[@]}"}; do [[ "$pre" == "$q" ]] && skip=yes; done
    [[ "$skip" == no && ( -e "$dir/$pre" || -L "$dir/$pre" ) ]] || continue
    if ! err=$(exec 9>&-; mkdir -p "$aside/$(dirname -- "$pre")" 2>&1 && mv -- "$dir/$pre" "$aside/$pre" 2>&1); then
      echo "main-sync: could not move $pre aside to $aside: ${err%%$'\n'*}${moved[0]:+; already moved there: ${moved[*]}}; not fast-forwarded"
      exit 3
    fi
    moved+=("$pre")
  done
fi
mout=$(exec 9>&-; g merge --ff-only -q "$ref" 2>&1) && mrc=0 || mrc=$?
if ((mrc != 0)); then
  echo "main-sync: cannot fast-forward $branch to $remote/$branch: $(head -n 1 <<<"$mout")${moved[0]:+; moved aside to $aside: ${moved[*]}}"
  exit 3
fi
msg="main-sync: fast-forwarded $branch $from..$(exec 9>&-; g rev-parse --short HEAD) from $remote/$branch"
[[ -z "${moved[0]:-}" ]] || msg+="; moved untracked ${moved[*]} aside to $aside"
echo "$msg"
