#!/usr/bin/env bash
# Exclusive lock on the host's test devices (emulators, simulators, attached hardware), shared by
# verification batches, discovery routines and anything else that drives a device.
#
# Usage: device-lock.sh <claim|release|status> --name WHO [--pid PID | --no-pid] [--token T]
#                       [--device ID]... [--path FILE | --state-dir DIR | --repo OWNER/REPO]
#                       [--stale-hours N]
#        device-lock.sh record --token T --device ID... [lock path flags]
#        device-lock.sh check (--name WHO | --token T) --device ID [--avd SUFFIX | --simulator]
#                             [lock path flags]
#   claim    exit 0 when WHO now holds the lock (prints "claimed", then "token <T>"); 3 when a live
#            holder has it. Each --device (an adb serial or a simulator UDID) is recorded as the
#            holder's device.
#   release  removes the lock when --token matches the holder's token, or when WHO is the holder's
#            name (a wrong --token is always refused); otherwise prints "not held by WHO", exit 0
#   status   free | held name=<who> pid=<pid> age=<seconds> live=<yes|no> [devices=<id,...>]
#   record   adds each --device to a live lock whose token is T (a simulator created after the
#            claim); prints "recorded <id,...>"; exit 4 when T does not hold a live lock
#   check    run before every adb or simctl command: exit 0 ("owned <ID> by <who>") only when a
#            live lock is held by WHO (or token T) and lists ID as its device; with --avd,
#            `spectra devices` must list ID among adb's devices (when its adb status is not ok, adb
#            is asked instead) and `adb -s ID emu avd name` must also end with SUFFIX; with
#            --simulator, `spectra devices` must list ID as booted, else `xcrun simctl list devices`
#            must list it (a simulator not yet booted). --avd and --simulator need spectra (#369).
#            Otherwise prints "not owned: <reason>", exit 4
# Exit codes: 0 ok, 2 usage, 3 held by another agent (claim) or guard busy, 4 not the holder or
# not owned (record, check).
# Lock file: line 1 "<pid> <ISO-8601 UTC timestamp> <name>" (an epoch timestamp is also read; this
# is the original format); line 2 "token=<T> start=<process start time>" (absent in old locks);
# line 3 "devices=<id,...>" (only when devices are recorded).
# A lock is stale (reclaimable by anyone) when its PID is dead, the PID now belongs to a different
# process (start time differs: PID reuse), or it is older than --stale-hours (default 9). An empty
# or partly written lock file (line 1 without a pid and a time: an older copy's claim between its
# create and its write) is held, not stale, until it is 10 s old by its mtime: a claim writes it
# in one printf, so a file left half-written that long has a dead writer. This copy never leaves
# one: it writes the whole lock to a temp file and links it into place.
# Guard (#503): claim, release and record read and rewrite the lock under a guard, a kernel flock
# on the plain file <path>.flock held on fd 9 (perl's flock(LOCK_EX|LOCK_NB) on the inherited fd,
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
# with its token or name. A host whose lanes each own a device gives each device its own lock file
# (--path or --state-dir per device), named in the lane's brief.
# Lock path, first match: --path; --state-dir DIR or $ORCHESTRATE_DEVICE_LOCK_DIR (DIR/device.lock);
# --repo, or the current checkout's repo (<state dir>/<owner>__<repo>/device.lock); outside any repo,
# <$ORCHESTRATE_STATE_DIR or ~/.claude/orchestrate>/device.lock. Never kills any process.
set -euo pipefail
# This script's directory with no subshell or dirname process: every script start pays for it (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"
orch_gh_priority normal

case "${1:-}" in -h | --help) orch_usage; exit 0 ;; -*) echo "device-lock.sh: unknown argument: $1" >&2; exit 2 ;; esac
cmd=${1:-}
if [[ -n "$cmd" ]]; then shift; fi
name="" pid=$PPID path="" repo="" stale=9 token="" sdir="" devs="" avd="" sim=0
while (($#)); do
  case "$1" in
    --name) name=$2; shift 2 ;;
    --pid) pid=$2; shift 2 ;;
    --no-pid) pid=0; shift ;;
    --token) token=$2; shift 2 ;;
    --path) path=$2; shift 2 ;;
    --state-dir) sdir=$2; shift 2 ;;
    --repo) repo=$2; shift 2 ;;
    --stale-hours) stale=$2; shift 2 ;;
    --device)
      [[ "${2:-}" =~ ^[A-Za-z0-9._:-]+$ ]] || { echo "device-lock.sh: bad --device: ${2:-}" >&2; exit 2; }
      devs=${devs:+$devs,}$2; shift 2 ;;
    --avd) avd=$2; shift 2 ;;
    --simulator) sim=1; shift ;;
    *) echo "device-lock.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done
case "$cmd" in claim | release | status | record | check) ;; *) orch_usage >&2; exit 2 ;; esac
[[ "$cmd" != claim || -n "$name" ]] || { echo "device-lock.sh: --name is required" >&2; exit 2; }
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
  elif r=$(orch_repo "$repo" 2>/dev/null) && [[ -n "$r" ]]; then
    path="$(orch_state_dir "$r")/device.lock"
  else
    d=$(orch_state_root)
    mkdir -p "$d"
    path="$d/device.lock"
  fi
fi

# Every child below closes fd 9 (9>&-, or exec 9>&- first in a $(...)): while a claim, release or
# record holds the guard's flock there, no child may keep it after the run ends.
# Process start time, or empty when the process does not exist.
proc_start() { ps -o lstart= -p "$1" 2>/dev/null 9>&- | sed 's/^ *//; s/ *$//; s/  */ /g' 9>&- || true; }
# mtime_age FILE: seconds since FILE last changed (the real clock, not ORCHESTRATE_NOW); empty
# when it is gone.
mtime_age() { perl -e '@s = stat($ARGV[0]) or exit 1; print time - $s[9]' "$1" 9>&- 2>/dev/null || true; }
partial_grace=10   # seconds an empty or partly written lock file, or a pid-less guard, stays held

# Sets h_pid h_at h_name h_token h_start h_devs age live and h_raw (the first three lines, as read)
# from the lock file; returns 1 when there is no lock.
read_lock() {
  [[ -f "$path" ]] || return 1
  local l1="" a
  h_pid="" h_at="" h_name="" h_token="" h_start="" h_devs="" extra="" third=""
  { read -r l1 || true; read -r extra || true; read -r third || true; } <"$path"
  h_raw=$l1$'\n'$extra$'\n'$third
  read -r h_pid h_at h_name <<<"$l1" || true
  if [[ "$third" == devices=* ]]; then h_devs=${third#devices=}; fi
  if [[ "${extra:-}" == token=* ]]; then
    h_token=${extra#token=}
    h_token=${h_token%% *}
    [[ "$extra" == *" start="* ]] && h_start=${extra#* start=}
  fi
  if ! [[ "$h_pid" =~ ^[0-9]+$ && -n "$h_at" ]]; then
    # Empty or partly written: held while its writer may still be writing it (see the header).
    a=$(exec 9>&-; mtime_age "$path")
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
  local a="" b="" c=""
  [[ -f "$path" ]] || return 1
  { read -r a || true; read -r b || true; read -r c || true; } <"$path"
  [[ "$a"$'\n'"$b"$'\n'"$c" == "$h_raw" ]]
}

# The guard: a kernel flock on $flock (fd 9), and, holding it, the older copies' guard directory
# (see the header).
flock="$path.flock" guard="$path.guard" held=no
wait_s=${ORCHESTRATE_DEVICE_LOCK_WAIT:-5}
# Only the commands that take the guard wait: status and check never read it.
case "$cmd" in claim | release | record)
  [[ "$wait_s" =~ ^[0-9]+$ ]] || { echo "device-lock.sh: ORCHESTRATE_DEVICE_LOCK_WAIT must be whole seconds" >&2; exit 2; } ;;
esac
flock_try() { perl -MFcntl=:flock -e 'open(my $f, ">&=", 9) or exit 2; flock($f, LOCK_EX|LOCK_NB) or exit 1'; }
# read_guard: g_pid and g_start from the guard directory's files (empty when absent).
read_guard() {
  g_pid="" g_start=""
  { read -r g_pid <"$guard/pid"; } 2>/dev/null || true
  { read -r g_start <"$guard/start"; } 2>/dev/null || true
}
own_guard() { read_guard; [[ "$g_pid" == "$$" && "$g_start" == "$mystart" ]]; }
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
        # start first: a run killed before its pid write leaves a pid-less guard, judged by age.
        if printf '%s\n' "$mystart" >"$guard/start" && printf '%s\n' "$$" >"$guard/pid" && own_guard; then
          held=yes
          return 0
        fi 2>/dev/null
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
# drop_guard (the EXIT trap): remove the guard directory while it is still this run's; the
# kernel drops the flock when the run ends.
drop_guard() {
  if [[ "$held" == yes ]] && own_guard; then
    rm -f "$guard/pid" "$guard/start" 9>&-
    rmdir "$guard" 9>&- 2>/dev/null || true
  fi
  held=no
}

case "$cmd" in
  status)
    if read_lock; then echo "held name=$h_name pid=$h_pid age=$age live=$live${h_devs:+ devices=$h_devs}"; else echo free; fi
    ;;
  claim)
    # Before the guard, so these children never see fd 9.
    new_token=$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')
    start=""
    ((pid == 0)) || start=$(proc_start "$pid")
    trap drop_guard EXIT
    take_guard || exit 3
    if read_lock; then
      if [[ "$live" == yes && "$h_name" != "$name" ]]; then echo "held by $h_name (pid $h_pid, ${age}s)"; exit 3; fi
      # Remove only the lock judged above.
      lock_unchanged || { echo "lost the race for $path"; exit 3; }
      rm -f "$path" 9>&-
    fi
    n=""; orch_now_into n
    ts=$(exec 9>&-; orch_iso "$n")
    fmt='%s %s %s\ntoken=%s start=%s\n'
    [[ -z "$devs" ]] || fmt="${fmt}devices=%s\\n"
    # The whole lock goes to a temp file, then link(2) puts it in place only if no lock is there:
    # no reader ever sees it half-written.
    tmp="$path.new.$$" ok=no
    # shellcheck disable=SC2059 # the format is built above from fixed pieces
    if { printf "$fmt" "$pid" "$ts" "$name" "$new_token" "$start" ${devs:+"$devs"} >"$tmp"; } 2>/dev/null &&
      perl -e 'link($ARGV[0], $ARGV[1]) or exit 1' "$tmp" "$path" 9>&- 2>/dev/null &&
      read_lock && [[ "$h_name" == "$name" && "$h_pid" == "$pid" && "$h_token" == "$new_token" ]]; then
      ok=yes
    fi
    rm -f "$tmp" 9>&- 2>/dev/null || true
    if [[ "$ok" == yes ]]; then
      echo "claimed"
      echo "token $new_token"
    else
      echo "lost the race for $path"; exit 3
    fi
    ;;
  release)
    trap drop_guard EXIT
    take_guard || exit 3
    if ! read_lock; then echo "not held by ${name:-token}"; exit 0; fi
    if [[ -n "$token" && "$h_token" != "$token" ]]; then echo "token does not match the holder"; exit 0; fi
    if [[ -z "$token" && "$h_name" != "$name" ]]; then echo "not held by $name"; exit 0; fi
    # Remove only the claim judged above (its token, pid and start).
    if lock_unchanged; then rm -f "$path" 9>&-; echo "released"; else echo "not held by ${name:-token}"; fi
    ;;
  record)
    trap drop_guard EXIT
    take_guard || exit 3
    if ! read_lock || [[ "$live" != yes || "$h_token" != "$token" ]]; then
      echo "not the holder: no live lock with that token"; exit 4
    fi
    all=$h_devs
    for d in ${devs//,/ }; do
      [[ ",$all," == *",$d,"* ]] || all=${all:+$all,}$d
    done
    { sed -n '1,2p' "$path" 9>&-; echo "devices=$all"; } >"$path.tmp.$$"
    lock_unchanged || { rm -f "$path.tmp.$$" 9>&-; echo "not the holder: no live lock with that token"; exit 4; }
    mv "$path.tmp.$$" "$path" 9>&-
    echo "recorded $all"
    ;;
  check)
    dev=$devs
    if ! read_lock || [[ "$live" != yes ]]; then echo "not owned: no live device lock at $path"; exit 4; fi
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
