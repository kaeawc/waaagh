#!/usr/bin/env bash
# Exclusive locks on the host's test devices (emulators, simulators, attached hardware), shared by
# verification batches, discovery routines and anything else that drives a device: one lock per
# device, and one for the whole host (#563).
#
# Usage: device-lock.sh <claim|release|status> --name WHO [--pid PID | --no-pid] [--token T]
#                       [--device ID]... [--host] [--path FILE | --state-dir DIR | --repo OWNER/REPO]
#                       [--host-path FILE] [--stale-hours N]
#        device-lock.sh record --token T --device ID... [lock path flags]
#        device-lock.sh check (--name WHO | --token T) --device ID [--avd SUFFIX | --simulator]
#                             [lock path flags]
#        device-lock.sh where [lock path flags]
#   claim    exit 0 when WHO now holds the lock (prints "claimed", then "token <T>"); 3 when a live
#            holder has it. With --device (an adb serial, simulator UDID, AVD name or golden id)
#            and no --host it takes one lock per device, <path>.d/<ID>.lock (. and : in ID written
#            %2E and %3A), all or none, under one token; refused while another live holder has one
#            of them, or while another name's live claim has the whole host. Under WHO's own live
#            host claim it acts as record: it adds each ID to the host claim's devices and prints
#            "claimed" and the host claim's token (that claim already keeps every other holder
#            out, #616). A failed claim removes only the locks it created: WHO's own
#            earlier lock on one of its devices is put back as it was. Usage errors (exit 2): an ID
#            whose lock file name would pass 230 bytes, and two IDs in one call that differ only in
#            case (one lock file on a case-insensitive disk; an ID given twice counts once).
#            Otherwise (--host, or no --device) it takes the host lock,
#            <host path>, recording any --device there; refused while another name holds it, and
#            while any device lock is live, WHO's own included (#616): a whole-host claim waits
#            for a drained host. With the host path at the state root (#626), the device locks of
#            every repo under that root count, and so does another repo's live host lock an older
#            copy wrote. So a host claim and a live device lock never coexist, and the marker below
#            stays in <path> while any device lock is live.
#   release  removes every lock (host and device) whose token is --token, or whose holder is WHO
#            (a wrong --token is always refused); otherwise prints "not held by WHO", exit 0
#   status   free, or one line per holder, the host lock first:
#            held name=<who> pid=<pid> age=<seconds> live=<yes|no> [devices=<id,...>]
#            With --host, only the whole-host claim's line, or free (boot-slot.sh reads it); with
#            --token T too, that line ends " own=yes" when T is the host claim's token.
#   record   adds each --device to the live claim whose token is T (a simulator created after the
#            claim): to a host lock's list, or, for a device claim, as a new device lock under the
#            same name and token, all or none (exit 3, adding none, while another live holder has
#            one of them); prints "recorded <id,...>"; exit 4 when T does not hold a live lock.
#            An ID that differs only in case from one of the claim's device locks is a usage
#            error (exit 2): on a case-insensitive disk both are one lock file.
#   where    prints "path <path>" and "host <host path>", the files the other commands would use;
#            boot-slot.sh resolves them once and passes --path and --host-path on each poll (#626)
#   check    run before every adb or simctl command: exit 0 ("owned <ID> by <who>") only when a
#            live lock is held by WHO (or token T) and lists ID as its device (ID's own lock, else
#            the host lock); with --avd,
#            `spectra devices` must list ID among adb's devices (when its adb status is not ok, adb
#            is asked instead) and `adb -s ID emu avd name` must also end with SUFFIX; with
#            --simulator, `spectra devices` must list ID as booted, else `xcrun simctl list devices`
#            must list it (a simulator not yet booted). --avd and --simulator need spectra (#369).
#            Otherwise prints "not owned: <reason>", exit 4
# Exit codes: 0 ok, 2 usage, 3 held by another agent (claim) or guard busy, 4 not the holder or
# not owned (record, check).
# Lock file (host and device locks alike): line 1 "<pid> <ISO-8601 UTC timestamp> <name>" (an epoch timestamp is also read; this
# is the original format); line 2 "token=<T> start=<process start time>" (absent in old locks);
# line 3 "devices=<id,...>" (only when devices are recorded).
# A lock is stale (reclaimable by anyone) when its PID is dead, the PID now belongs to a different
# process (start time differs: PID reuse), or it is older than --stale-hours (default 9). An empty
# or partly written lock file (line 1 without a pid and a time: an older copy's claim between its
# create and its write) is held, not stale, until it is 10 s old by its mtime: a claim writes it
# in one printf, so a file left half-written that long has a dead writer. This copy never leaves
# one: it writes the whole lock to a temp file and links it into place.
# Guard (#503): claim, release and record read and rewrite the lock under a guard, a kernel flock
# on the plain file <host path>.flock (<path>.flock when the host path is <path>) held on fd 9 (perl's flock(LOCK_EX|LOCK_NB) on the inherited fd,
# polled every 0.05 s for $ORCHESTRATE_DEVICE_LOCK_WAIT seconds, default 5; then exit 3). The
# flock belongs to the open file description, so the kernel drops it when the run ends, SIGKILL
# included: nothing stale to judge. Every child and $(...) run while it is held has fd 9 closed.
# Holding the flock, a run also takes the older copies' guard, the directory <path>.guard with
# the file pid ($$, the format older copies read) and the file start (its start time; older
# copies ignore it), so an older copy of this script excludes against this one. It removes that
# directory on exit only while pid and start are still its own. A <path>.guard left there is
# judged by its holder: waited on while that pid is alive (and, when a start file is there, has
# that start time); removed once it is dead, after re-reading that pid and start just before the
# removal; one with no pid file is waited on until it is 10 s old (an older copy writes its pid
# right after its mkdir), then removed. A claim or release removes the lock file only when it
# still reads exactly as it did when judged (token, pid and start included).
# Device locks are taken, judged and removed under the same guard as the host lock, so a host
# claim and a device claim never both pass their checks. models/device-lock models the host lock
# only. An older copy knows no device locks, only <path>. So while any device lock is live, <path>
# holds a marker (this copy never takes the host beside a live device lock, #616; only a live host
# claim already there, such as an older copy's, stands in for it) in the format older copies
# read as a live holder that never goes stale: "0 9999999999 per-device-locks" (no PID, so no PID check; a timestamp far
# in the future, so never too old), then a random token. An older copy's claim (device or host),
# record and check are then refused. This copy reads the marker as "device locks present", never
# as a host holder (status does not list it), and refuses --name per-device-locks. Under the
# guard, every claim, release and record ends by writing the marker when a device lock is live
# and <path> is absent or stale, and removing it when none is live. A device holder that dies
# without a release leaves the marker until the next claim, release or record of this copy, or
# its next status or check: those take the guard (one try, no wait) only when the marker is
# there and no device lock is live, and remove it. When the guard is busy, status prints a
# "marker per-device-locks" line that says how to clear it. (An older copy blocked by it prints
# "held by per-device-locks (pid 0, -<n>s)": the negative age is the marker's future timestamp.)
# Every guarded run first removes <path>.d/<ID>.lock.old.<pid> files whose pid is dead: the
# earlier lock a claim set aside, left by a claim killed before it ended.
# Residuals with an older copy (models/device-lock, DeviceLock_flock_mixed.cfg); between older
# copies the same races were there before. Update every copy together.
# - An older copy breaks a guard on a kill -0 verdict that may be out of date: one that judged a
#   dead guard just before this run broke it and took its own can then rm -rf this run's guard,
#   and both are inside.
# - The reverse, in this run's break: between its re-read of a dead guard's pid and start and its
#   rm -f pid start; rmdir, an older copy can rightly break that guard and take it again; this run
#   then deletes the older copy's fresh guard (its pid file; rmdir then empties the path), and both
#   are inside. The window is a few system calls.
# - The 10 s rule for a pid-less guard assumes an older copy writes its pid within 10 s of its
#   mkdir. One stopped longer in between (SIGSTOP, a suspended host) has its guard removed, and
#   its pid write then fails unnoticed (an older copy ignores it), so both are inside.
# --pid should be a durable process (the session's long-lived shell), not a command substitution;
# it defaults to this script's parent. --no-pid records no holder PID, so liveness is decided by
# age alone (use it when the claiming shell is short-lived, e.g. a subshell); release such a lock
# with its token or name. A lane claims the devices it creates per device at creation, and shared
# devices (goldens, a long-lived AVD) by name; --host only for whole-host measurements.
# Lock path <path> (device locks go in <path>.d/), first match: --path; --state-dir DIR or
# $ORCHESTRATE_DEVICE_LOCK_DIR (DIR/device.lock); --repo, or the current checkout's repo
# (<state root>/<owner>__<repo>/device.lock); outside any repo, <state root>/device.lock (the state
# root is $ORCHESTRATE_STATE_DIR or ~/.claude/orchestrate). A checkout whose repo cannot be read
# (several remotes and gh offline) falls back to <state root>/device.lock with a warning on stderr.
# Host path (the whole-host claim, #626): --host-path; else <state root>/host-claim.lock, one file
# for the host whatever the current directory's repo, when <path> is in the state root's layout
# (<state root>/device.lock or <state root>/<dir>/device.lock, however it was named: --path and
# --state-dir naming a repo's file still see the host claim); else <path> itself (a dir named by
# --path, --state-dir or ORCHESTRATE_DEVICE_LOCK_DIR outside the state root keeps everything, as
# before). When the host path is not <path>, the guard's flock is <host path>.flock (one for the
# host, so a host claim and a device claim in any repo never both pass their checks) and its
# directory stays <path>.guard (older copies'). Older copies read only <path>: while the host
# claim is live, every guarded run (claim, release, record, and a status or check that finds a
# stand-in out of date) writes in its <path> a copy of the host lock, its lines then
# "copy=host-claim", in place of the marker. An older copy reads the copy as the live holder
# (same name, pid, start and time), so in the claimant's repo, and in any repo where this copy
# has run since, it claims no device and no host; in other repos it does not see the claim (it
# never saw another repo's). This copy reads a copy as a stand-in, never a holder: it is rewritten
# when the host lock changes (a record) and removed when the claim ends (the release removes every
# copy of its token under the state root, each holding that repo's <path>.guard too; one whose
# guard is busy, and a dead claimant's, goes at that repo's next guarded run, status or check). Residual: an older copy run under the claimant's own --name may record into,
# re-claim or release the copy, not the host file. Never kills any process.
set -euo pipefail
# This script's directory with no subshell or dirname process: every script start pays for it (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"
orch_gh_priority normal

case "${1:-}" in -h | --help) orch_usage; exit 0 ;; -*) echo "device-lock.sh: unknown argument: $1" >&2; exit 2 ;; esac
cmd=${1:-}
if [[ -n "$cmd" ]]; then shift; fi
name="" pid=$PPID path="" hpath="" repo="" stale=9 token="" sdir="" devs="" avd="" sim=0 host=0
marker_name=per-device-locks marker_at=9999999999   # the marker in <path> (see the header)
copy_line=copy=host-claim   # the last line of a copy of the host claim in <path> (see the header)
# add_dev ID: append ID to devs once; exit 2 when its lock file name would be too long, or when
# another ID of this call differs from it only in case.
add_dev() {
  local e=${1//./%2E}
  e=${e//:/%3A}
  ((${#e} <= 225)) || { echo "device-lock.sh: --device too long for a lock file name (${#e} bytes encoded, at most 225): $1" >&2; exit 2; }
  if [[ ",$devs," == *",$1,"* ]]; then return 0; fi
  shopt -s nocasematch
  if [[ ",$devs," == *",$1,"* ]]; then shopt -u nocasematch; echo "device-lock.sh: --device $1 and another --device differ only in case (one lock file on a case-insensitive disk)" >&2; exit 2; fi
  shopt -u nocasematch
  devs=${devs:+$devs,}$1
}
while (($#)); do
  case "$1" in
    --name) name=$2; shift 2 ;;
    --pid) pid=$2; shift 2 ;;
    --no-pid) pid=0; shift ;;
    --token) token=$2; shift 2 ;;
    --path) path=$2; shift 2 ;;
    --host-path) hpath=$2; shift 2 ;;
    --state-dir) sdir=$2; shift 2 ;;
    --repo) repo=$2; shift 2 ;;
    --stale-hours) stale=$2; shift 2 ;;
    --device)
      [[ "${2:-}" =~ ^[A-Za-z0-9._:-]+$ ]] || { echo "device-lock.sh: bad --device: ${2:-}" >&2; exit 2; }
      add_dev "$2"; shift 2 ;;
    --avd) avd=$2; shift 2 ;;
    --simulator) sim=1; shift ;;
    --host) host=1; shift ;;
    *) echo "device-lock.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done
case "$cmd" in claim | release | status | record | check | where) ;; *) orch_usage >&2; exit 2 ;; esac
[[ "$cmd" == claim || "$cmd" == status || "$host" == 0 ]] || { echo "device-lock.sh: --host is for claim and status" >&2; exit 2; }
[[ "$cmd" != claim || -n "$name" ]] || { echo "device-lock.sh: --name is required" >&2; exit 2; }
[[ "$name" != "$marker_name" ]] || { echo "device-lock.sh: --name $marker_name is reserved" >&2; exit 2; }
[[ "$cmd" != release || -n "$name" || -n "$token" ]] || { echo "device-lock.sh: --name or --token is required" >&2; exit 2; }
[[ "$cmd" != record || ( -n "$token" && -n "$devs" ) ]] || { echo "device-lock.sh: record needs --token and --device" >&2; exit 2; }
[[ "$cmd" != check || ( ( -n "$name" || -n "$token" ) && -n "$devs" && "$devs" != *,* ) ]] ||
  { echo "device-lock.sh: check needs --name or --token, and one --device" >&2; exit 2; }
[[ "$pid" =~ ^[0-9]+$ ]] || { echo "device-lock.sh: --pid must be a number" >&2; exit 2; }

if [[ -z "$path" ]]; then
  [[ -n "$sdir" ]] || sdir=${ORCHESTRATE_DEVICE_LOCK_DIR:-}
  if [[ -n "$sdir" ]]; then
    mkdir -p "$sdir"
    path="$sdir/device.lock"
  else
    d=$(orch_state_root)
    mkdir -p "$d"
    [[ -n "$hpath" ]] || hpath="$d/host-claim.lock"
    if r=$(orch_repo "$repo" 2>/dev/null) && [[ -n "$r" ]]; then
      path="$(orch_state_dir "$r")/device.lock"
    else
      path="$d/device.lock"
      # Outside any repo this is the documented path; inside one, a failed lookup is named (#626).
      if git rev-parse --git-dir >/dev/null 2>&1; then echo "device-lock.sh: warning: could not read this checkout's repository (orch_repo: several remotes and gh failed?); using $path for device locks, not the repo's own" >&2; fi
    fi
  fi
fi
# A path in the state root's own layout (<state root>/device.lock or <state root>/<dir>/device.lock,
# as --path, --state-dir or ORCHESTRATE_DEVICE_LOCK_DIR may name it) still has the host claim in
# <state root>/host-claim.lock, so a caller naming a repo's file sees the host claim (#626), even
# a repo dir not created yet (its parent is resolved instead; nothing is created, #727).
if [[ -z "$hpath" && "${path##*/}" == device.lock ]]; then
  d=$(orch_state_root)
  pd=${path%/*}
  if [[ -d "$d" ]]; then
    rp=$(cd -P "$d" && pwd) pp=""
    if [[ -d "$pd" ]]; then
      pp=$(cd -P "$pd" && pwd)
    elif [[ "$pd" == */* && -d "${pd%/*}" && "${pd##*/}" != . && "${pd##*/}" != .. && -n "${pd##*/}" ]]; then
      pp=$(cd -P "${pd%/*}" && pwd)/${pd##*/}
    fi
    if [[ -n "$pp" && ( "$pp" == "$rp" || "${pp%/*}" == "$rp" ) ]]; then hpath="${d%/}/host-claim.lock"; fi
  fi
fi
[[ -n "$hpath" ]] || hpath=$path
if [[ "$hpath" != "$path" ]]; then mkdir -p "${hpath%/*}"; fi
if [[ "$cmd" == where ]]; then printf 'path %s\nhost %s\n' "$path" "$hpath"; exit 0; fi

# Every child below closes fd 9 (9>&-, or exec 9>&- first in a $(...)): while a claim, release or
# record holds the guard's flock there, no child may keep it after the run ends.
# Process start time, or empty when the process does not exist.
proc_start() { ps -o lstart= -p "$1" 2>/dev/null 9>&- | sed 's/^ *//; s/ *$//; s/  */ /g' 9>&- || true; }
# mtime_age FILE: seconds since FILE last changed (the real clock, not ORCHESTRATE_NOW); empty
# when it is gone.
mtime_age() { perl -e '@s = stat($ARGV[0]) or exit 1; print time - $s[9]' "$1" 9>&- 2>/dev/null || true; }
partial_grace=10   # seconds an empty or partly written lock file, or a pid-less guard, stays held

# Device locks: <path>.d/<ID>.lock (#563). dev_file_into VAR ID sets VAR to ID's lock file, with
# . and : written %2E and %3A (--device allows only [A-Za-z0-9._:-], so no name is . or ..);
# dev_of FILE sets o_dev to the device of a lock file there.
ddir="$path.d"
dev_file_into() { local e=${2//./%2E}; e=${e//:/%3A}; printf -v "$1" '%s/%s.lock' "$ddir" "$e"; }
dev_of() { o_dev=${1##*/}; o_dev=${o_dev%.lock}; o_dev=${o_dev//%2E/.}; o_dev=${o_dev//%3A/:}; }
lk=$path   # the lock file read_lock and lock_unchanged read
split=no   # yes when the host claim has its own file (#626)
if [[ "$hpath" != "$path" ]]; then split=yes; fi

# Sets h_pid h_at h_name h_token h_start h_devs age live and h_raw (the first three lines, as read)
# from the lock file $lk; returns 1 when there is no lock.
read_lock() {
  [[ -f "$lk" ]] || return 1
  local l1="" a
  h_pid="" h_at="" h_name="" h_token="" h_start="" h_devs="" h_copy=no extra="" third="" fourth=""
  { read -r l1 || true; read -r extra || true; read -r third || true; read -r fourth || true; } <"$lk"
  h_raw=$l1$'\n'$extra$'\n'$third$'\n'$fourth
  read -r h_pid h_at h_name <<<"$l1" || true
  if [[ "$third" == devices=* ]]; then h_devs=${third#devices=}; fi
  if [[ "$third" == "$copy_line" || "$fourth" == "$copy_line" ]]; then h_copy=yes; fi
  if [[ "${extra:-}" == token=* ]]; then
    h_token=${extra#token=}
    h_token=${h_token%% *}
    [[ "$extra" == *" start="* ]] && h_start=${extra#* start=}
  fi
  h_key="$l1"$'\n'"$h_token"$'\n'"$h_start"$'\n'"$h_devs"   # what a copy of this lock must match
  if ! [[ "$h_pid" =~ ^[0-9]+$ && -n "$h_at" ]]; then
    # Empty or partly written: held while its writer may still be writing it (see the header).
    a=$(exec 9>&-; mtime_age "$lk")
    age=${a:-0} live=yes
    ((age <= partial_grace)) || live=no
    return 0
  fi
  local at=$h_at
  [[ "$at" =~ ^[0-9]+$ ]] || at=$(exec 9>&-; jq -rn --arg t "$at" '$t | sub("\\.[0-9]+"; "") | fromdateiso8601' 2>/dev/null || echo 0)
  orch_now_into a
  age=$((a - at))
  live=yes
  if ((age > stale * 3600)); then
    live=no
  elif ((h_pid > 0)); then
    if ! kill -0 "$h_pid" 2>/dev/null; then
      live=no
    elif [[ -n "$h_start" && "$(exec 9>&-; proc_start "$h_pid")" != "$h_start" ]]; then
      live=no # PID was reused by an unrelated process
    fi
  fi
}
# lock_unchanged: the lock file still reads exactly as read_lock read it (h_raw).
lock_unchanged() {
  local a="" b="" c="" e=""
  [[ -f "$lk" ]] || return 1
  { read -r a || true; read -r b || true; read -r c || true; read -r e || true; } <"$lk"
  [[ "$a"$'\n'"$b"$'\n'"$c"$'\n'"$e" == "$h_raw" ]]
}

# The guard: a kernel flock on $flock (fd 9), and, holding it, the older copies' guard directory
# (see the header).
flock="$hpath.flock" guard="$path.guard" held=no
wait_s=${ORCHESTRATE_DEVICE_LOCK_WAIT:-5}
# Only the commands that always take the guard wait: status and check take it only to clear a
# stale marker, with one try and no wait.
case "$cmd" in
  claim | release | record)
    [[ "$wait_s" =~ ^[0-9]+$ ]] || { echo "device-lock.sh: ORCHESTRATE_DEVICE_LOCK_WAIT must be whole seconds" >&2; exit 2; } ;;
  *) wait_s=0 ;;
esac
flock_try() { perl -MFcntl=:flock -e 'open(my $f, ">&=", 9) or exit 2; flock($f, LOCK_EX|LOCK_NB) or exit 1'; }
# read_guard [DIR]: g_pid and g_start from the guard directory's files (empty when absent); DIR
# defaults to this repo's guard, as for own_guard, write_guard and free_guard.
read_guard() {
  local d=${1:-$guard}
  g_pid="" g_start=""
  { read -r g_pid <"$d/pid"; } 2>/dev/null || true
  { read -r g_start <"$d/start"; } 2>/dev/null || true
}
own_guard() { read_guard "${1:-$guard}"; [[ "$g_pid" == "$$" && "$g_start" == "$mystart" ]]; }
# write_guard [DIR] (just made by mkdir): start first (a run killed before its pid write leaves a
# pid-less guard, judged by age), then pid, then read back as this run's.
write_guard() {
  local d=${1:-$guard}
  { printf '%s\n' "$mystart" >"$d/start" && printf '%s\n' "$$" >"$d/pid"; } 2>/dev/null && own_guard "$d"
}
# free_guard [DIR]: remove the guard directory (its caller has just read it back as this run's).
free_guard() {
  local d=${1:-$guard}
  rm -f "$d/pid" "$d/start" 9>&-
  rmdir "$d" 9>&- 2>/dev/null || true
}
# holder_alive PID START: PID runs and, when START is known, still has that start time.
holder_alive() {
  kill -0 "$1" 2>/dev/null || ps -p "$1" >/dev/null 2>&1 9>&- || return 1
  [[ -z "$2" || "$(exec 9>&-; proc_start "$1")" == "$2" ]]
}
# guard_busy: 0 while a live holder (or a fresh pid-less mkdir) has the guard directory; 1 when it
# is gone or was just removed as dead, so the caller tries its mkdir again at once.
guard_busy() {
  local p s a
  [[ -d "$guard" ]] || return 1
  read_guard; p=$g_pid s=$g_start
  if [[ -z "$p" ]]; then
    a=$(exec 9>&-; mtime_age "$guard")
    [[ -n "$a" ]] || return 1
    ((a > partial_grace)) || return 0
    read_guard
    [[ -z "$g_pid" ]] || return 0
    # rmdir fails, leaving it, if a pid file landed after all.
    rm -f "$guard/start" 9>&-
    rmdir "$guard" 9>&- 2>/dev/null || true
    return 1
  fi
  if [[ "$p" =~ ^[0-9]+$ ]] && holder_alive "$p" "$s"; then return 0; fi
  # Dead: remove it only while it is still the guard judged.
  read_guard
  [[ "$g_pid" == "$p" && "$g_start" == "$s" ]] || return 1
  rm -f "$guard/pid" "$guard/start" 9>&-
  rmdir "$guard" 9>&- 2>/dev/null || true
  return 1
}
take_guard() {
  local i rc flocked=no
  mystart=$(proc_start $$)
  { exec 9>>"$flock"; } 2>/dev/null || { echo "device-lock.sh: cannot open $flock" >&2; return 1; }
  for ((i = 0; i <= wait_s * 20; i++)); do
    if [[ "$flocked" == no ]]; then
      rc=0; flock_try || rc=$?
      ((rc <= 1)) || { echo "device-lock.sh: cannot lock $flock (perl flock exit $rc)" >&2; break; }
      ((rc == 1)) || flocked=yes
    fi
    if [[ "$flocked" == yes ]]; then
      if mkdir "$guard" 9>&- 2>/dev/null; then
        if write_guard; then
          held=yes
          sweep_old
          return 0
        fi
        continue
      fi
      guard_busy || continue
    fi
    ((i == wait_s * 20)) || sleep 0.05 9>&-
  done
  exec 9>&-
  echo "device-lock.sh: could not take $guard" >&2
  return 1
}
# sweep_old (holding the guard): remove each <ID>.lock.old.<pid> whose pid is dead, the earlier
# lock a claim killed mid-way set aside (take_device). A live pid's file is its claim's.
sweep_old() {
  local f p
  for f in "$ddir"/*.lock.old.*; do
    [[ -e "$f" ]] || continue
    p=${f##*.}
    [[ "$p" =~ ^[0-9]+$ ]] || continue
    if ! holder_alive "$p" ""; then rm -f "$f" 9>&-; fi
  done
}
# drop_guard (the EXIT trap): remove the guard directory while it is still this run's; the
# kernel drops the flock when the run ends.
drop_guard() {
  if [[ "$held" == yes ]] && own_guard; then
    sync_marker || true
    free_guard
  fi
  held=no
}

# put_lock FILE DEVS: write the lock (pid ts name new_token start, DEVS when set) to a temp file,
# then link(2) it into place only if no lock is there, so no reader ever sees it half-written;
# 0 when it is there and reads back as this claim's.
put_lock() {
  local tmp="$1.new.$$" fmt='%s %s %s\ntoken=%s start=%s\n' rc=1
  [[ -z "$2" ]] || fmt="${fmt}devices=%s\\n"
  lk=$1
  # shellcheck disable=SC2059 # the format is built above from fixed pieces
  if { printf "$fmt" "$pid" "$ts" "$name" "$new_token" "$start" ${2:+"$2"} >"$tmp"; } 2>/dev/null &&
    perl -e 'link($ARGV[0], $ARGV[1]) or exit 1' "$tmp" "$1" 9>&- 2>/dev/null &&
    read_lock && [[ "$h_name" == "$name" && "$h_pid" == "$pid" && "$h_token" == "$new_token" ]]; then rc=0; fi
  rm -f "$tmp" 9>&- 2>/dev/null || true
  return "$rc"
}
# clear_judged FILE: remove FILE, a lock judged free to take (absent, stale, or WHO's own), only
# while it still reads as judged; 1 when it changed.
clear_judged() {
  lk=$1
  read_lock || return 0
  [[ "$live" != yes || "$h_name" == "$name" ]] || is_stand_in || return 1
  lock_unchanged || return 1
  rm -f "$1" 9>&-
}
# any_device_holder: 0, with the read_lock fields and o_dev set, when any live device lock is
# held, WHO's own included (#616: a host claim on top of one would let an older copy take the host
# once the host claim's PID dies, the device lock still live).
any_device_holder() {
  local f
  for f in "$ddir"/*.lock; do
    [[ -e "$f" ]] || continue
    lk=$f
    read_lock || continue
    if [[ "$live" == yes ]]; then dev_of "$f"; return 0; fi
  done
  return 1
}
# read_host: read_lock on the host path when it is its own file (split); 1 otherwise or when absent.
read_host() { [[ "$split" == yes ]] || return 1; lk=$hpath; read_lock; }
# host_wide_holder (split, under the guard): 0, with the read_lock fields and o_dev set, when a
# device lock is live in any repo dir under the host path's dir (the state root) or in that dir's
# own device.lock.d, or when another repo's <path> holds another name's live host lock (an older
# copy's; not a marker); o_dev is empty then. The host flock keeps this copy's claims out while it
# looks; older copies in other repos take only their own guard (#626).
host_wide_holder() {
  local f d=${hpath%/*}
  for f in "$d"/device.lock.d/*.lock "$d"/*/device.lock.d/*.lock; do
    [[ -e "$f" ]] || continue
    lk=$f
    read_lock || continue
    if [[ "$live" == yes ]]; then dev_of "$f"; return 0; fi
  done
  for f in "$d"/device.lock "$d"/*/device.lock; do
    [[ -e "$f" && "$f" != "$path" ]] || continue
    lk=$f
    if read_lock && ! is_stand_in && [[ "$live" == yes && "$h_name" != "$name" ]]; then o_dev=""; return 0; fi
  done
  return 1
}
# holder_match: the lock just read is the caller's (its token when --token is given, else WHO).
holder_match() { if [[ -n "$token" ]]; then [[ "$h_token" == "$token" ]]; else [[ "$h_name" == "$name" ]]; fi; }
# token_devices_into VAR: the devices of every device lock whose token is $token.
token_devices_into() {
  local f l=""
  for f in "$ddir"/*.lock; do
    [[ -e "$f" ]] || continue
    lk=$f
    read_lock || continue
    [[ "$h_token" == "$token" ]] || continue
    dev_of "$f"
    l=${l:+$l,}$o_dev
  done
  printf -v "$1" '%s' "$l"
}
# is_marker: the lock just read is the marker older copies see while device locks are live.
is_marker() { [[ "$h_name" == "$marker_name" && "$h_pid" == 0 && "$h_at" == "$marker_at" ]]; }
# is_stand_in: the lock just read is a marker or a copy of the host claim (#626): what this copy
# writes in <path> for older copies, never a holder of its own.
is_stand_in() { is_marker || [[ "$h_copy" == yes ]]; }
# want_stand_in: what <path> should hold for older copies; sets want to copy (a live host claim in
# its own file; want_key is its h_key and want_lines its lines), marker (a live device lock) or none.
want_stand_in() {
  local f
  want=none want_key="" want_lines=""
  if read_host && [[ "$live" == yes ]]; then
    want=copy want_key=$h_key
    want_lines=$(exec 9>&-; sed -n '1,3p' "$hpath")
    [[ "$want_lines" == *$'\n'token=* ]] || want=none   # still being written: next time
    return 0
  fi
  for f in "$ddir"/*.lock; do
    [[ -e "$f" ]] || continue
    lk=$f
    if read_lock && [[ "$live" == yes ]]; then want=marker; return 0; fi
  done
}
# stand_in_ok: the stand-in just read from <path> is the one want_stand_in asked for.
stand_in_ok() {
  if is_marker; then [[ "$want" == marker ]]; else [[ "$want" == copy && "$h_key" == "$want_key" ]]; fi
}
# sync_marker (under the guard, as a claim, release or record ends): <path> holds a copy of the
# host claim while one is live in its own file, else the marker while a device lock is live, else
# no stand-in; a live lock that is no stand-in (an older copy's host claim) stays.
sync_marker() {
  local t tmp="$path.new.$$"
  want_stand_in
  lk=$path
  if read_lock; then
    if is_stand_in; then
      if stand_in_ok; then return 0; fi
    else
      # A live host claim (or one an older copy is still writing): older copies see it already.
      [[ "$live" != yes && "$want" != none ]] || return 0
    fi
    lock_unchanged || return 0
    rm -f "$path" 9>&-
  fi
  case "$want" in
    copy) { printf '%s\n%s\n' "$want_lines" "$copy_line" >"$tmp"; } 2>/dev/null || return 0 ;;
    marker)
      t=$(exec 9>&-; od -An -N8 -tx1 /dev/urandom | tr -d ' \n')
      { printf '0 %s %s\ntoken=%s start=\n' "$marker_at" "$marker_name" "$t" >"$tmp"; } 2>/dev/null || return 0 ;;
    *) return 0 ;;
  esac
  perl -e 'link($ARGV[0], $ARGV[1]) or exit 1' "$tmp" "$path" 9>&- 2>/dev/null || true
  rm -f "$tmp" 9>&- 2>/dev/null || true
}
# drop_copies T (split, under the guard, the host claim T just released): remove the copies of it
# that runs in other repos left in their <path> (this one's goes in sync_marker). The host flock
# keeps this copy's runs there out, not an older copy's, which takes only that repo's
# <path>.guard: so each copy is judged and removed holding that guard too (one mkdir, no wait),
# taken as take_guard takes it (write_guard's read-back first) and given back as drop_guard gives
# it back (only while it is still this run's), so an older copy's new lock in place of a dead
# claimant's copy is never removed (#727). A busy guard leaves the copy for that repo's next
# guarded run, status or check.
drop_copies() {
  local f g d=${hpath%/*}
  [[ -n "$1" ]] || return 0
  for f in "$d"/device.lock "$d"/*/device.lock; do
    [[ -e "$f" && "$f" != "$path" ]] || continue
    lk=$f
    read_lock && [[ "$h_copy" == yes && "$h_token" == "$1" ]] || continue
    g=$f.guard
    mkdir "$g" 9>&- 2>/dev/null || continue
    if write_guard "$g" && read_lock && [[ "$h_copy" == yes && "$h_token" == "$1" ]]; then
      rm -f "$f" 9>&-
    fi
    if own_guard "$g"; then free_guard "$g"; fi
  done
}
# stale_marker: 0 when <path> holds a stand-in that is not the one wanted (the device locks or
# host claim it stood for are gone).
stale_marker() {
  lk=$path
  read_lock && is_stand_in || return 1
  want_stand_in
  lk=$path
  read_lock && is_stand_in || return 1
  ! stand_in_ok
}
# host_record (under the guard, the host lock just read, $lk): add each --device to its devices
# list, setting all to the new list; 1 when the lock changed since it was read.
host_record() {
  local d
  all=$h_devs
  for d in ${devs//,/ }; do
    [[ ",$all," == *",$d,"* ]] || all=${all:+$all,}$d
  done
  { sed -n '1,2p' "$lk" 9>&-; echo "devices=$all"; } >"$lk.tmp.$$"
  lock_unchanged || { rm -f "$lk.tmp.$$" 9>&-; return 1; }
  mv "$lk.tmp.$$" "$lk" 9>&-
}
# take_device FILE ID: put this claim's lock on ID in FILE. WHO's own earlier lock there is kept
# as FILE.old.<pid> until the claim ends, so give_back can put it back.
take_device() {
  rm -f "$1.old.$$" 9>&-
  lk=$1
  if read_lock && [[ "$live" == yes && "$h_name" == "$name" ]]; then
    lock_unchanged || return 1
    perl -e 'link($ARGV[0], $ARGV[1]) or exit 1' "$1" "$1.old.$$" 9>&- 2>/dev/null || return 1
    rm -f "$1" 9>&-
  else
    clear_judged "$1" || return 1
  fi
  put_lock "$1" "$2"
}
# give_back FILE: undo take_device: remove this claim's lock, then put back WHO's earlier one.
give_back() {
  lk=$1
  if read_lock && [[ "$h_token" == "$new_token" ]] && lock_unchanged; then rm -f "$1" 9>&-; fi
  if [[ -e "$1.old.$$" ]]; then perl -e 'link($ARGV[0], $ARGV[1])' "$1.old.$$" "$1" 9>&- 2>/dev/null || true; fi
  rm -f "$1.old.$$" 9>&-
}

# status and check: a marker no live device lock stands for (its holder died) is removed under
# the guard, so older copies are not kept out until this copy's next claim, release or record.
marker_left=no
case "$cmd" in status | check)
  if stale_marker; then
    trap drop_guard EXIT
    if take_guard 2>/dev/null; then drop_guard; fi
    trap - EXIT
    if stale_marker; then marker_left=yes; fi
  fi ;;
esac

case "$cmd" in
  status)
    any=no hl=() hlive=()
    # host_line: the line of the host lock just read.
    host_line() {
      local mine=""
      if [[ "$host" == 1 && -n "$token" && "$h_token" == "$token" ]]; then mine=" own=yes"; fi
      hl+=("held name=$h_name pid=$h_pid age=$age live=$live${h_devs:+ devices=$h_devs}$mine"); hlive+=("$live")
    }
    # The host claim's own file (#626), then <path>: an older copy's host lock. The marker is no
    # holder: the device locks it stands for are listed below.
    if read_host; then host_line; fi
    lk=$path
    if read_lock && ! is_stand_in; then host_line; fi
    if [[ "$host" == 1 ]]; then
      # One line: the first live one, else the first one, else free.
      pick=""
      for i in ${hl[@]+"${!hl[@]}"}; do if [[ -z "$pick" && "${hlive[i]}" == yes ]]; then pick=$i; fi; done
      if [[ -z "$pick" && ${#hl[@]} -gt 0 ]]; then pick=0; fi
      if [[ -n "$pick" ]]; then echo "${hl[pick]}"; else echo free; fi
      exit 0
    fi
    for i in ${hl[@]+"${!hl[@]}"}; do echo "${hl[i]}"; any=yes; done
    if [[ "$marker_left" == yes ]]; then
      echo "marker per-device-locks (or a copy of a host claim) at $path with no live claim it stands for: older copies are refused until it goes; clear it with device-lock.sh release --name <any name>"
      any=yes
    fi
    # One line per device claim: its device locks grouped by token (a partly written one alone).
    keys=() heads=() kdevs=()
    for f in "$ddir"/*.lock; do
      [[ -e "$f" ]] || continue
      lk=$f
      read_lock || continue
      dev_of "$f"
      key=${h_token:-file:$f} i=0
      while ((i < ${#keys[@]})) && [[ "${keys[i]}" != "$key" ]]; do i=$((i + 1)); done
      if ((i == ${#keys[@]})); then keys+=("$key"); heads+=("held name=$h_name pid=$h_pid age=$age live=$live"); kdevs+=("$o_dev"); else kdevs[i]+=",$o_dev"; fi
    done
    for i in "${!keys[@]}"; do echo "${heads[i]} devices=${kdevs[i]}"; any=yes; done
    if [[ "$any" == no ]]; then echo free; fi
    ;;
  claim)
    # Before the guard, so these children never see fd 9.
    new_token=$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')
    start=""
    ((pid == 0)) || start=$(proc_start "$pid")
    trap drop_guard EXIT
    take_guard || exit 3
    n=""; orch_now_into n
    ts=$(exec 9>&-; orch_iso "$n")
    lk=$path
    if [[ -n "$devs" && "$host" == 0 ]]; then
      # A device claim: refused while another name's live claim has the whole host, or another
      # name one of its devices. Under WHO's own live host claim it records the devices there, as
      # record does: no other holder can be live beside a host claim. The host claim's own file
      # first (#626), then <path> (an older copy's host lock).
      if read_host && [[ "$live" == yes ]]; then
        [[ "$h_name" == "$name" ]] || { echo "held by $h_name (pid $h_pid, ${age}s) for the whole host"; exit 3; }
        host_record || { echo "lost the race for $hpath"; exit 3; }
        echo "claimed"
        echo "token $h_token"
        exit 0
      fi
      lk=$path
      if read_lock && ! is_stand_in && [[ "$live" == yes ]]; then
        [[ "$h_name" == "$name" ]] || { echo "held by $h_name (pid $h_pid, ${age}s) for the whole host"; exit 3; }
        host_record || { echo "lost the race for $path"; exit 3; }
        echo "claimed"
        echo "token $h_token"
        exit 0
      fi
      for d in ${devs//,/ }; do
        dev_file_into lk "$d"
        if read_lock && [[ "$live" == yes && "$h_name" != "$name" ]]; then echo "held by $h_name (pid $h_pid, ${age}s) on device $d"; exit 3; fi
      done
      mkdir -p "$ddir" 9>&- 2>/dev/null || true
      taken=()
      for d in ${devs//,/ }; do
        dev_file_into f "$d"
        if take_device "$f" "$d"; then taken+=("$f"); continue; fi
        # All or none: undo this run's device locks (this one included), putting back WHO's own
        # earlier ones. ${a[@]+...}: bash 3.2 calls an empty array unbound.
        for f in ${taken[@]+"${taken[@]}"} "$f"; do give_back "$f"; done
        echo "lost the race for $d"; exit 3
      done
      for f in ${taken[@]+"${taken[@]}"}; do rm -f "$f.old.$$" 9>&-; done
      echo "claimed"
      echo "token $new_token"
      exit 0
    fi
    # A host claim (--host, or no --device): refused while another name holds the host lock, or
    # while any device lock is live, WHO's own included (the marker only says device locks are
    # there: they are judged next). Split (#626): the host file, an older copy's host lock in
    # <path>, and every repo's device locks under the state root.
    if read_host && [[ "$live" == yes && "$h_name" != "$name" ]]; then echo "held by $h_name (pid $h_pid, ${age}s)"; exit 3; fi
    lk=$path
    if read_lock && ! is_stand_in; then
      if [[ "$live" == yes && "$h_name" != "$name" ]]; then echo "held by $h_name (pid $h_pid, ${age}s)"; exit 3; fi
    fi
    if any_device_holder; then echo "held by $h_name (pid $h_pid, ${age}s) on device $o_dev: release the device claims first (device-lock.sh release --name $h_name)"; exit 3; fi
    if [[ "$split" == yes ]] && host_wide_holder; then
      if [[ -n "$o_dev" ]]; then echo "held by $h_name (pid $h_pid, ${age}s) on device $o_dev in ${lk%/device.lock.d/*}: release the device claims first (device-lock.sh release --name $h_name)"; exit 3; fi
      echo "held by $h_name (pid $h_pid, ${age}s) at $lk"; exit 3
    fi
    # Remove only the lock judged above.
    clear_judged "$hpath" || { echo "lost the race for $hpath"; exit 3; }
    if put_lock "$hpath" "$devs"; then
      echo "claimed"
      echo "token $new_token"
    else
      echo "lost the race for $hpath"; exit 3
    fi
    ;;
  release)
    trap drop_guard EXIT
    take_guard || exit 3
    removed=0 mismatch=no
    # Remove only the claims judged here (their token, pid and start): device locks, then the host's.
    for f in "$ddir"/*.lock; do
      [[ -e "$f" ]] || continue
      lk=$f
      if read_lock && holder_match && lock_unchanged; then rm -f "$f" 9>&-; removed=$((removed + 1)); fi
    done
    lk=$path
    if read_lock && ! is_stand_in; then
      if holder_match; then
        if lock_unchanged; then rm -f "$path" 9>&-; removed=$((removed + 1)); fi
      elif [[ -n "$token" ]]; then
        mismatch=yes
      fi
    fi
    if read_host; then
      if holder_match; then
        if lock_unchanged; then rm -f "$hpath" 9>&-; removed=$((removed + 1)); drop_copies "$h_token"; fi
      elif [[ -n "$token" ]]; then
        mismatch=yes
      fi
    fi
    if ((removed > 0)); then
      echo "released"
    elif [[ "$mismatch" == yes ]]; then
      echo "token does not match the holder"
    else
      echo "not held by ${name:-token}"
    fi
    ;;
  record)
    trap drop_guard EXIT
    take_guard || exit 3
    lk=$path
    if { read_host && [[ "$live" == yes && "$h_token" == "$token" ]]; } ||
      { lk=$path; read_lock && ! is_stand_in && [[ "$live" == yes && "$h_token" == "$token" ]]; }; then
      # A host claim (its own file, #626, or <path>): its lock lists the devices.
      host_record || { echo "not the holder: no live lock with that token"; exit 4; }
      echo "recorded $all"
      exit 0
    fi
    # A device claim: each new device gets its own lock under the claim's name, pid and token.
    found=no
    for f in "$ddir"/*.lock; do
      [[ -e "$f" ]] || continue
      lk=$f
      if read_lock && [[ "$live" == yes && "$h_token" == "$token" ]]; then found=yes; break; fi
    done
    [[ "$found" == yes ]] || { echo "not the holder: no live lock with that token"; exit 4; }
    pid=$h_pid ts=$h_at name=$h_name new_token=$token start=$h_start
    # A new ID that differs only in case from one of the claim's devices is one lock file on a
    # case-insensitive disk: check would then find the claim's lock, listing the other spelling.
    token_devices_into mine
    for d in ${devs//,/ }; do
      [[ ",$mine," != *",$d,"* ]] || continue
      shopt -s nocasematch
      if [[ ",$mine," == *",$d,"* ]]; then
        shopt -u nocasematch
        echo "device-lock.sh: --device $d differs only in case from a device of this claim (recorded: $mine; one lock file on a case-insensitive disk)" >&2; exit 2
      fi
      shopt -u nocasematch
    done
    # All or none: judge every device first, then add the new ones, removing them all on a failure.
    add=""
    for d in ${devs//,/ }; do
      dev_file_into f "$d"
      lk=$f
      if read_lock && [[ "$live" == yes && "$h_token" == "$token" ]]; then continue; fi
      if read_lock && [[ "$live" == yes ]]; then echo "held by $h_name (pid $h_pid, ${age}s) on device $d"; exit 3; fi
      add=${add:+$add,}$d
    done
    made=()
    for d in ${add//,/ }; do
      dev_file_into f "$d"
      if clear_judged "$f" && put_lock "$f" "$d"; then made+=("$f"); continue; fi
      for f in ${made[@]+"${made[@]}"}; do lk=$f; if read_lock && [[ "$h_token" == "$token" ]] && lock_unchanged; then rm -f "$f" 9>&-; fi; done
      echo "lost the race for $d"; exit 3
    done
    token_devices_into all
    echo "recorded $all"
    ;;
  check)
    dev=$devs
    # The device's own lock, else the host lock (a host claim lists its devices): its own file
    # (#626), then <path>.
    dev_file_into lk "$dev"
    if { ! read_lock || [[ "$live" != yes ]]; } && ! { read_host && [[ "$live" == yes ]]; }; then
      lk=$path
      if ! read_lock || [[ "$live" != yes ]] || is_stand_in; then
        # No lock covers ID: name the caller's own device claim, when it has one.
        for f in "$ddir"/*.lock; do
          [[ -e "$f" ]] || continue
          lk=$f
          if read_lock && [[ "$live" == yes ]] && holder_match; then
            who=$h_name token=$h_token mine=""
            token_devices_into mine
            echo "not owned: $dev is not a device of $who (recorded: $mine)"; exit 4
          fi
        done
        echo "not owned: no live device lock at $path"; exit 4
      fi
    fi
    if [[ -n "$token" && "$h_token" != "$token" ]] || [[ -z "$token" && "$h_name" != "$name" ]]; then
      echo "not owned: the lock is held by $h_name"; exit 4
    fi
    if [[ ",$h_devs," != *",$dev,"* ]]; then
      echo "not owned: $dev is not a device of $h_name (recorded: ${h_devs:-none})"; exit 4
    fi
    if [[ -n "$avd" ]] || ((sim)); then
      # Which devices the host has comes from spectra (#369); its error names what is missing.
      orch_spectra_require devices || { echo "not owned: spectra cannot list the host's devices"; exit 4; }
      # spectra exits non-zero with a verdict; its JSON is the answer.
      djson=$(orch_spectra devices --json 2>/dev/null || true)
      # dev_status SECTION: spectra's status for that probe (ok, not_found, server_not_running, ...).
      dev_status() { jq -r --arg s "$1" '.[$s].status // "" | strings' <<<"$djson" 2>/dev/null || true; }
    fi
    if [[ -n "$avd" ]]; then
      # With its adb status not ok (server_not_running: spectra does not start one), adb below decides.
      if [[ "$(dev_status android)" == ok ]] &&
        ! jq -e --arg d "$dev" 'any(.android.devices[]?; .serial == $d)' <<<"$djson" >/dev/null 2>&1; then
        echo "not owned: spectra lists no Android device $dev"; exit 4
      fi
      # The AVD name comes from adb until spectra reports it (kaeawc/spectra#704).
      got=$(adb -s "$dev" emu avd name 2>/dev/null | sed -n '1{s/\r$//;p;}' || true)
      [[ -n "$got" ]] || { echo "not owned: adb could not read the AVD name of $dev"; exit 4; }
      [[ "$got" == *"$avd" ]] || { echo "not owned: $dev runs AVD $got, not *$avd"; exit 4; }
    fi
    if ((sim)) && ! { [[ "$(dev_status ios_simulators)" == ok ]] &&
      jq -e --arg d "$dev" 'any(.ios_simulators.booted[]?; .udid == $d)' <<<"$djson" >/dev/null 2>&1; }; then
      # spectra lists only booted simulators (kaeawc/spectra#704), and check also runs before
      # `simctl boot`: a simulator it does not list as booted is looked up with simctl.
      list=$(xcrun simctl list devices 2>/dev/null || true)
      [[ "$list" == *"$dev"* ]] || { echo "not owned: simctl lists no simulator $dev"; exit 4; }
    fi
    echo "owned $dev by $h_name"
    ;;
esac
