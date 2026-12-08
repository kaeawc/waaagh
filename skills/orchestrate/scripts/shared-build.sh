#!/usr/bin/env bash
# Build once per commit for lanes that verify the same tree (#215). The first lane of a sharing class
# builds into a shared directory keyed by tree fingerprint (fingerprint.sh) under a lock, and marks
# it complete; other lanes on the same fingerprint wait for the marker and use those artifacts
# instead of building them again. Lanes of other classes build privately, as #213 does.
#
# Usage: shared-build.sh [--class CLASS] [--name NAME] [--artifact PATH]... [--copy DEST]
#                        [--wait SECONDS] [--dir PATH] [--status] -- CMD...
#   --class     the lane's command class (default $ORCHESTRATE_LANE_CLASS, else impl). Classes in
#               $ORCHESTRATE_BUILD_SHARE (default "verify device"; off disables) share builds; any
#               other class runs CMD itself into its lane build dir (_build_dirs.sh)
#   --name      what CMD builds (e.g. android-debug); default a hash of CMD and the --artifact paths.
#               Lanes share a build only when fingerprint and name match
#   --artifact  a worktree-relative path CMD produces, copied into the artifacts dir after CMD
#               succeeds (repeatable). CMD may also write into $ORCHESTRATE_SHARED_BUILD_OUT itself
#   --copy      also copy the artifacts into DEST (writable), for a tool that writes next to them
#   --wait      longest wait for another lane's build of the same key (default
#               $ORCHESTRATE_SHARED_WAIT or 3600); then exit 75
#   --dir       the worktree (default .)
#   --status    build nothing: print the row (ready | missing | private) and exit 0 if ready, else 1
# Output: CMD's output, then one TSV row on stdout:  shared-build  built|reused|private  DIR
#   DIR holds the artifacts at their worktree-relative paths (DEST with --copy). A shared DIR is
#   read-only: point the test at it (an APK path, a prebuilt runner), never build into it.
# Layout: <build root>/shared/<fingerprint>--<name>, with a .done marker (fingerprint, name, built_at,
# lane). It is built in <key>.tmp-<PID> and renamed into place after .done is written, so a failed
# or partial build leaves no marker and the next lane rebuilds.
# Lock (#523): a kernel flock on <key>.flock (fd 9; the kernel drops it when the run ends, SIGKILL
# included) and, holding it, the directory <key>.lock with an owner file (pid, start time, lane),
# which older copies still wait on. Both are held for the whole build. Holding the flock, a run
# removes a <key>.lock whose holder is dead (pid gone, or alive with another start time) or that has
# no pid and is over 1 minute old, after re-reading pid and start just before the removal; only the
# flock holder judges or removes it, so two waiters never both break it, and a live holder's lock is
# never broken, however long its build runs (a hung build holds its key until it is killed; waiters
# exit 75 at --wait). CMD and every slow child run with fd 9 closed, so a build left running by a
# killed lane never keeps the lock (models/shared-build-lock). An older copy does not see the flock;
# it reads line 2 (the start time) as no build start, so it breaks a new holder's lock only when
# that holder's pid is gone: update every copy together. The prune sweep removes a <key>.flock
# whose build dir and <key>.lock are gone, holding its flock (#533); a run that opened the file
# before that unlink would lock a dead inode, so having the flock, it checks that the path still
# names the file it locked (dev and inode) and, if not, opens the path again and retries.
# A run frees <key>.lock (its own, or a dead holder's) by renaming it, holding the flock, to a
# tombstone <key>.lock.dead.<pid>.<random>, then removing that, so a run killed mid-release leaves
# no pid-less <key>.lock to wait out for a minute (#538, as #531 did for hold.sh); the next run to
# take the flock removes the tombstones left, and so does the prune sweep with the flock file of a
# build that is gone. Older copies ignore tombstones.
# After a build, shared builds past $ORCHESTRATE_SHARED_BUILD_KEEP (default 3) or
# $ORCHESTRATE_SHARED_BUILD_MAX_MB (default 20480) are pruned; wt-cleanup.sh lists them as build rows.
# Run CMD through gate-slot.sh (shared-build.sh -- gate-slot.sh -- ./gradlew ...) to keep host load
# bounded; the wait here holds no gate slot.
# Env (tests): ORCHESTRATE_NOW starts a fake clock that advances SHARED_BUILD_POLL (default 5) s per
# wait; SHARED_BUILD_SLEEP is the real sleep per wait (default the poll). With
# ORCHESTRATE_SHARED_BUILD_TEST_PAUSE=DIR, a run that has renamed a lock to its tombstone marks
# DIR/buried and waits (10 s at most) for DIR/go before removing it.
# Exit: CMD's exit code | 75 another lane's build not done within --wait | 1 an --artifact missing,
#       or the lock file cannot be opened or written | 2 usage
set -euo pipefail
# This script's directory with no subshell or dirname process: every script start pays for it (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"
# shellcheck source=_slots.sh
source "$here/_slots.sh"
# shellcheck source=_build_dirs.sh
source "$here/_build_dirs.sh"

usage() { echo "usage: shared-build.sh [--class C] [--name N] [--artifact P]... [--copy D] [--wait S] [--dir P] [--status] -- CMD..." >&2; exit 2; }
class=${ORCHESTRATE_LANE_CLASS:-impl} name="" copy="" wait_s=${ORCHESTRATE_SHARED_WAIT:-3600} dir=. status=no
artifacts=()
while (($#)); do
  case "$1" in
    --class | --name | --artifact | --copy | --wait | --dir) [[ $# -ge 2 ]] || usage ;;
  esac
  case "$1" in
    --class) class=$2; shift 2 ;;
    --name) name=$2; shift 2 ;;
    --artifact)
      case "$2" in /* | .. | ../* | */.. | */../* | "") echo "shared-build.sh: --artifact must be a path inside the worktree: $2" >&2; exit 2 ;; esac
      artifacts+=("$2"); shift 2 ;;
    --copy) copy=$2; shift 2 ;;
    --wait) wait_s=$2; shift 2 ;;
    --dir) dir=$2; shift 2 ;;
    --status) status=yes; shift ;;
    -h | --help) awk 'NR == 1 { next } /^#/ { print; next } { exit }' "$0"; exit 0 ;;
    --) shift; break ;;
    *) echo "shared-build.sh: unknown argument: $1" >&2; usage ;;
  esac
done
[[ "$wait_s" =~ ^[0-9]+$ ]] || { echo "shared-build.sh: --wait needs seconds: $wait_s" >&2; exit 2; }
[[ $# -gt 0 || "$status" == yes ]] || usage
[[ -n "$name" || $# -gt 0 ]] || { echo "shared-build.sh: --status without CMD needs --name" >&2; exit 2; }
[[ -d "$dir" ]] || { echo "shared-build.sh: no such directory: $dir" >&2; exit 2; }

wt=$(cd "$dir" && lane_build_worktree)
if [[ -z "$name" ]]; then
  name=$(printf '%s\0' "$@" -- ${artifacts[@]+"${artifacts[@]}"} | git hash-object --stdin)
  name=${name:0:12}
fi
name=$(printf '%s' "$name" | tr -c 'A-Za-z0-9._-' '_')
# The sweep and the prune read .lock, .lock.dead.*, .flock and .tmp-* names as locks, tombstones
# and staging dirs: a name holding one would let them take another key's files for its own.
case "$name" in *.lock* | *.flock* | *.tmp-*) echo "shared-build.sh: --name must not contain .lock, .flock or .tmp-: $name" >&2; exit 2 ;; esac
lane=${ORCHESTRATE_LANE_ID:-${wt##*/}}
poll=${SHARED_BUILD_POLL:-5} virt=0

# The clock: real time, or with ORCHESTRATE_NOW a fake one that each wait moves on by the poll.
now() { if [[ -n "${ORCHESTRATE_NOW:-}" ]]; then echo $((ORCHESTRATE_NOW + virt)); else date +%s; fi; }
nap() { sleep "${SHARED_BUILD_SLEEP:-$poll}" 9>&-; virt=$((virt + poll)); }

# copy_into SRC DEST: the artifacts of SRC (without its markers) into DEST, writable.
copy_into() {
  mkdir -p "$2"
  cp -R "$1/." "$2/"
  rm -f "$2/.done" "$2/.used"
  chmod -R u+w "$2"
}

# finish VERDICT DIR: print the result row (after the --copy, which it names instead).
finish() {
  local d=$2
  if [[ -n "$copy" ]]; then copy_into "$d" "$copy"; d=$(cd "$copy" && pwd -P); fi
  printf 'shared-build\t%s\t%s\n' "$1" "$d"
}

# collect DEST: copy each --artifact from the worktree into DEST; 1 when one is missing.
collect() {
  local a
  for a in ${artifacts[@]+"${artifacts[@]}"}; do
    [[ -e "$wt/$a" ]] || { echo "shared-build.sh: CMD succeeded but --artifact $a is missing in $wt" >&2; return 1; }
    mkdir -p "$1/$(dirname -- "$a")"
    cp -R "$wt/$a" "$1/$a"
  done
}

# A tree with no fingerprint (not a checkout) cannot be shared: build privately.
fp=""
if shared_build_shares "$class"; then
  fp=$("$here/fingerprint.sh" --dir "$wt" --fingerprint-only 2>/dev/null || true)
  [[ -n "$fp" ]] || echo "shared-build.sh: no tree fingerprint for $wt; building privately" >&2
fi

if [[ -z "$fp" ]]; then
  out="$(lane_build_dir "$wt")/artifacts/$name"
  if [[ "$status" == yes ]]; then printf 'shared-build\tprivate\t%s\n' "$out"; exit 1; fi
  rm -rf "$out"
  mkdir -p "$out"
  rc=0
  (cd "$wt" && ORCHESTRATE_SHARED_BUILD_OUT="$out" "$@") || rc=$?
  ((rc == 0)) || exit "$rc"
  collect "$out" || exit 1
  finish private "$out"
  exit 0
fi

root=$(shared_build_root) key="$fp--$name"
final="$root/$key" lock="$root/$key.lock"
if [[ "$status" == yes ]]; then
  if shared_build_complete "$final" "$fp"; then printf 'shared-build\tready\t%s\n' "$final"; exit 0; fi
  printf 'shared-build\tmissing\t%s\n' "$final"
  exit 1
fi
mkdir -p "$root"

# The lock (see the header): the flock on $flockf (fd 9), then, holding it, the directory $lock with
# an owner file (pid, start time, lane; the protocol of device-lock.sh's guard, as in lane-claim.sh
# and hold.sh). Every slow child run while fd 9 is open closes it (9>&-), CMD above all.
flockf="$root/$key.flock" locked=no flocked=no mystart="" o_pid="" o_start=""
# flock_try: 0 the flock, 1 another run has it, 2 fd 9 unusable, 3 locked a file no longer at
# $flockf (the sweep removed it, #533): open the path again and retry.
flock_try() {
  perl -MFcntl=:flock -e 'open(my $f, ">&=", 9) or exit 2; flock($f, LOCK_EX|LOCK_NB) or exit 1;
    my @a = stat($f); my @b = stat($ARGV[0]); exit 3 unless @b && $a[0] == $b[0] && $a[1] == $b[1]' "$flockf"
}
flock_open() { { exec 9>>"$flockf"; } 2>/dev/null || { echo "shared-build.sh: cannot open $flockf" >&2; exit 1; }; }
# proc_start PID: its start time (ps lstart, spaces squeezed), empty when it is gone.
proc_start() { ps -o lstart= -p "$1" 2>/dev/null 9>&- | sed 's/^ *//; s/ *$//; s/  */ /g' 9>&- || true; }
# read_owner: o_pid and o_start, lines 1 and 2 of the owner file (empty when absent).
read_owner() {
  o_pid="" o_start=""
  { { read -r o_pid; read -r o_start; } <"$lock/owner"; } 2>/dev/null || true
}
own_lock() { read_owner; [[ "$o_pid" == "$$" && "$o_start" == "$mystart" ]]; }
# owner_alive PID START: PID runs and, when START is known, still has that start time. An older
# copy's line 2 is the epoch it took the lock, not a start time: there only the pid is checked.
owner_alive() {
  kill -0 "$1" 2>/dev/null || ps -p "$1" >/dev/null 2>&1 9>&- || return 1
  [[ -z "$2" || "$2" =~ ^[0-9]+$ || "$(exec 9>&-; proc_start "$1")" == "$2" ]]
}
# lock_busy (with the flock held): 0 while $lock is a live holder's, or pid-less and under 1 minute
# old; 1 when it is gone or was just removed as dead, so the caller tries mkdir again.
lock_busy() {
  local p s
  [[ -d "$lock" ]] || return 1
  read_owner; p=$o_pid s=$o_start
  if [[ -z "$p" ]]; then
    [[ -n "$(exec 9>&-; find "$lock" -maxdepth 0 -mmin +1 2>/dev/null)" ]] || return 0
  elif [[ "$p" =~ ^[0-9]+$ ]] && owner_alive "$p" "$s"; then
    return 0
  fi
  # Remove it only while it is still the lock judged, and holds nothing else (else leave it, and wait).
  read_owner
  [[ "$o_pid" == "$p" && "$o_start" == "$s" ]] || return 0
  [[ -z "$(exec 9>&-; find "$lock" -mindepth 1 -maxdepth 1 ! -name owner 2>/dev/null)" ]] || return 0
  echo "shared-build.sh: breaking the stale build lock of $key (holder ${p:-unknown})" >&2
  bury || return 0
  return 1
}
# bury (with the flock held): rename $lock to a tombstone, $lock.dead.<pid>.<random>, in one step,
# then remove the tombstone. A run killed between the two leaves a tombstone, which no run waits
# on, never a pid-less $lock that blocks every run on the key for a minute (#538); the next flock
# holder sweeps it (sweep).
bury() {
  local t="$lock.dead.$$.$RANDOM" d=${ORCHESTRATE_SHARED_BUILD_TEST_PAUSE:-} i
  mv "$lock" "$t" 9>&- 2>/dev/null || return 1
  if [[ -n "$d" ]]; then touch "$d/buried"; for ((i = 0; i < 100; i++)); do [[ -e "$d/go" ]] && break; sleep 0.1 9>&-; done; fi
  rm -rf "$t" 9>&-
}
# sweep (on taking the flock): remove the tombstones of runs killed mid-bury. Every run holds the
# flock while it buries, so a tombstone the flock holder sees is no live run's.
sweep() {
  local t
  for t in "$lock".dead.*; do [[ ! -d "$t" ]] || rm -rf "$t" 9>&-; done
}
# take_dir (with the flock held): mkdir $lock; when it is there, judge it, and mkdir again at once
# if it was gone or removed as dead.
take_dir() {
  mkdir "$lock" 9>&- 2>/dev/null && return 0
  lock_busy && return 1
  mkdir "$lock" 9>&- 2>/dev/null
}
# lock_take: the flock (kept across rounds once held), then the directory. 1: try again after a nap.
lock_take() {
  local rc
  if [[ "$flocked" == no ]]; then
    rc=0; flock_try || rc=$?
    while ((rc == 3)); do flock_open; rc=0; flock_try || rc=$?; done
    ((rc <= 1)) || { echo "shared-build.sh: cannot lock $flockf (perl flock exit $rc)" >&2; exit 1; }
    ((rc == 0)) || return 1
    flocked=yes
    sweep
  fi
  take_dir || return 1
  locked=yes
  if printf '%s\n%s\n%s\n' "$$" "$mystart" "$lane" >"$lock/owner" 2>/dev/null && own_lock; then return 0; fi
  bury || true; locked=no; echo "shared-build.sh: could not write the owner of $lock" >&2; exit 1
}
# lock_release (after the build, and in the EXIT trap): remove the directory (bury) while it is
# still this run's; the kernel drops the flock when fd 9 closes.
lock_release() {
  if [[ "$locked" == yes ]] && own_lock; then bury || true; fi
  locked=no flocked=no
  exec 9>&-
}

reuse() {
  printf '%s\n' "$(now)" >"$final/.used" 2>/dev/null || true
  finish reused "$final"
  exit 0
}

mystart=$(proc_start $$)
flock_open
stage="$root/$key.tmp-$$"
trap 'lock_release; [[ -e "$stage" ]] && shared_build_remove "$stage" 9>&-; true' EXIT
deadline=$(($(now) + wait_s)) said=no
while :; do
  shared_build_complete "$final" "$fp" && reuse
  if lock_take; then break; fi
  if (($(now) >= deadline)); then
    echo "shared-build.sh: $key is still being built by $(sed -n 3p "$lock/owner" 2>/dev/null || echo another lane) after ${wait_s}s; not building it a second time" >&2
    exit 75
  fi
  if [[ "$said" == no ]]; then
    echo "shared-build.sh: waiting for $(sed -n 3p "$lock/owner" 2>/dev/null || echo another lane) to finish building $key" >&2
    said=yes
  fi
  nap
done

# Finished while this lane waited for the lock.
if shared_build_complete "$final" "$fp"; then lock_release; reuse; fi
if [[ -e "$final" ]]; then shared_build_remove "$final" 9>&- || true; fi
mkdir -p "$stage"
rc=0
(cd "$wt" && ORCHESTRATE_SHARED_BUILD_OUT="$stage" "$@") 9>&- || rc=$?   # CMD must not keep the lock
if ((rc != 0)); then
  echo "shared-build.sh: build of $key failed (exit $rc); no completion marker, the next lane rebuilds" >&2
  exit "$rc"
fi
collect "$stage" 9>&- || exit 1
printf 'fingerprint\t%s\nname\t%s\nbuilt_at\t%s\nlane\t%s\n' "$fp" "$name" "$(now)" "$lane" >"$stage/.done"
printf '%s\n' "$(now)" >"$stage/.used"
find "$stage" -mindepth 1 ! -name .used -exec chmod a-w {} + 2>/dev/null 9>&- || true
mv "$stage" "$final" 9>&-
lock_release
# Keep shared builds within the cap; the build just made is the newest and always stays.
if cwds=$(proc_cwds "$(build_root)" | cut -f2-); then shared_builds_sweep yes "$cwds" "$final" >&2; fi
finish built "$final"
