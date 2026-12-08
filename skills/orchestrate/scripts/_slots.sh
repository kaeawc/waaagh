#!/usr/bin/env bash
# Host-wide counting semaphores for gate-slot.sh, heavy-build-slot.sh and boot-slot.sh.
# Source, do not execute. (The process-cwd listing is _lib.sh's proc_cwds, from spectra, #331.)
# A slot is a directory (mkdir is atomic) holding "holder": three lines, PID, process start time, label.
# A holder whose PID is gone, or whose PID now belongs to a different process (start time differs),
# is stale: its slot is renamed away atomically (mv) and taken. A live PID whose start time cannot be
# read (ps failed under load, now or at claim time) is live: nothing sweeps a slot it cannot disprove.
# Sweeping and claiming run under a per-pool lock (a flock on POOL/.lock.flock, fd 8, and under it
# the directory POOL/.lock; see slot_lock), so a sweeper never acts on a verdict about a slot that was
# claimed since (#236): every process that makes or moves a slot dir holds it, and slot_release
# removes only its own live claim, which no sweeper judges stale (models/slots-lock, #524). The
# holder is hard-linked into place (ln fails if one exists), and a claim whose slot vanished
# mid-write retries instead of running unslotted.
# Re-entrancy (#313): both wrappers export the slot they hold to their command
# (ORCHESTRATE_SLOT_HELD, the slot dir, and ORCHESTRATE_SLOT_HOLDER, the PID). A wrapper started
# inside that command finds the marker with slot_held and runs inside the ancestor's slot instead of
# waiting on it: a holder waiting on itself is alive, so stale-holder reclaim never frees it. The
# marker counts only while that PID still holds that slot, so one inherited by a process that
# outlived its wrapper is ignored.
# Nothing here kills a process.

slot_root() { echo "${ORCHESTRATE_SLOT_DIR:-${ORCHESTRATE_STATE_DIR:-$HOME/.claude/orchestrate}/slots}"; }

proc_start() { ps -o lstart= -p "$1" 2>/dev/null | sed 's/^ *//; s/ *$//; s/  */ /g' || true; }

# slot_live DIR: the slot's holder is a running process (the same one that claimed it, as far as
# can be told: a start time that cannot be read, then or now, does not make a live PID stale).
slot_live() {
  local pid start now
  [[ -f "$1/holder" ]] || return 1
  pid=$(sed -n 1p "$1/holder" 2>/dev/null || true)
  start=$(sed -n 2p "$1/holder" 2>/dev/null || true)
  [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null || return 1
  [[ -n "$start" ]] || return 0
  now=$(proc_start "$pid")
  [[ -z "$now" || "$now" == "$start" ]]
}

# The pool lock (#524): a kernel flock on POOL/.lock.flock, on fd 8 (fd 9 is the flock of
# shared-build.sh, which sources this file, and of hold.sh and main-sync.sh; nothing that sources
# this file may use fd 8), and, held under it, the directory POOL/.lock with files start
# and pid: the process that holds both (slot_try's own process, a $(...) subshell in the wrappers).
# Only the flock holder judges or removes the directory, after re-reading it, so two waiters never
# both break it and a verdict on a lock that changed hands is never acted on. The directory is
# stale when its pid is gone, or alive with another start time; a pid without a start time (an
# older copy's lock) or no pid at all, when it is also over a minute old. A live holder with a
# start time is never broken. The directory is released, and broken, by renaming it to a tombstone
# first (slot_lock_bury, #531). The kernel drops the flock when its process ends, SIGKILL included;
# slot_unlock closes fd 8 before slot_try returns, so no wrapper's command ever holds it.
slot_flock_try() { perl -MFcntl=:flock -e 'open(my $f, ">&=", 8) or exit 2; flock($f, LOCK_EX|LOCK_NB) or exit 1'; }

# slot_lock_busy LOCKDIR (with the flock held): 0 while the lock is a live holder's, or young and
# not provably dead; 1 when it is gone or was just removed, so the caller runs mkdir again.
slot_lock_busy() {
  local lock=$1 p s p2 s2 now
  [[ -d "$lock" ]] || return 1
  p=$(sed -n 1p "$lock/pid" 2>/dev/null || true) s=$(sed -n 1p "$lock/start" 2>/dev/null || true)
  if [[ "$p" =~ ^[0-9]+$ ]] && kill -0 "$p" 2>/dev/null; then
    if [[ -n "$s" ]]; then
      now=$(proc_start "$p")
      [[ -n "$now" && "$now" != "$s" ]] || return 0
    else
      [[ -n "$(find "$lock" -maxdepth 0 -mmin +1 2>/dev/null)" ]] || return 0
    fi
  elif ! [[ "$p" =~ ^[0-9]+$ ]]; then
    [[ -n "$(find "$lock" -maxdepth 0 -mmin +1 2>/dev/null)" ]] || return 0
  fi
  # Remove it only while it is still the lock judged, and holds nothing else (else leave it, and wait).
  p2=$(sed -n 1p "$lock/pid" 2>/dev/null || true) s2=$(sed -n 1p "$lock/start" 2>/dev/null || true)
  [[ "$p2" == "$p" && "$s2" == "$s" ]] || return 0
  [[ -z "$(find "$lock" -mindepth 1 -maxdepth 1 ! -name pid ! -name start 2>/dev/null)" ]] || return 0
  slot_pause lockbreak
  slot_lock_bury "$lock" || return 0
  return 1
}

# slot_lock_bury LOCKDIR (with the flock held): rename the lock dir to a tombstone,
# LOCKDIR.dead.<pid>.<random>, in one step, then remove the tombstone. A process killed between the
# two leaves a tombstone, which nobody waits on, never a pid-less lock that blocks every wrapper for
# a minute (#531); the next flock holder sweeps it (slot_lock_sweep).
slot_lock_bury() {
  local t="$1.dead.${slot_me:-$$}.$RANDOM"
  mv "$1" "$t" 2>/dev/null || return 1
  slot_pause bury
  rm -rf "$t"
}

# slot_lock_sweep LOCKDIR (on taking the flock): remove the tombstones of processes killed mid-bury.
# Every process holds the flock while it buries, so a tombstone the flock holder sees is no live one's.
slot_lock_sweep() {
  local t
  for t in "$1".dead.*; do [[ ! -d "$t" ]] || rm -rf "$t"; done
}

# slot_lock POOLDIR: take the pool's sweep/claim lock (about 1 s of tries); 1 if still busy (fd 8
# is then closed). Sets slot_me and slot_mystart, the holder written into the lock.
slot_lock() {
  local lock="$1/.lock" _ rc flocked=no said=no
  { exec 8>>"$1/.lock.flock"; } 2>/dev/null || return 1
  # This process's own pid, also in a $(...) subshell; bash 3.2 has no BASHPID.
  slot_me=${BASHPID:-$(exec sh -c 'echo "$PPID"')}
  slot_mystart=$(proc_start "$slot_me")
  for _ in $(seq 1 20); do
    if [[ "$flocked" == no ]]; then
      rc=0; slot_flock_try || rc=$?
      ((rc <= 1)) || break
      ((rc == 1)) || { flocked=yes; slot_lock_sweep "$lock"; }
    fi
    if [[ "$flocked" == yes ]]; then
      if mkdir "$lock" 2>/dev/null; then
        # start first: a process killed before its pid write leaves a pid-less lock, judged by age.
        { printf '%s\n' "$slot_mystart" >"$lock/start" && printf '%s\n' "$slot_me" >"$lock/pid"; } 2>/dev/null && return 0
        slot_lock_bury "$lock" || true
        break
      fi
      slot_lock_busy "$lock" || continue
    fi
    [[ "$said" == yes ]] || { slot_pause lockwait nowait; said=yes; }
    sleep 0.05 8>&-
  done
  exec 8>&-
  return 1
}

# slot_unlock POOLDIR: drop the lock directory while it is still this process's, then the flock.
slot_unlock() {
  local lock="$1/.lock"
  local p s
  p=$(sed -n 1p "$lock/pid" 2>/dev/null || true) s=$(sed -n 1p "$lock/start" 2>/dev/null || true)
  if [[ -n "${slot_me:-}" && "$p" == "$slot_me" && "$s" == "${slot_mystart:-}" ]]; then slot_lock_bury "$lock" || true; fi
  exec 8>&- # the kernel drops the flock
}

# slot_try POOL N PID LABEL: take a free (or stale) slot of POOL for PID; prints the slot dir.
slot_try() {
  local pool n=$2 pid=$3 label=$4 i d tomb _ lost rc=1
  pool="$(slot_root)/$1"
  mkdir -p "$pool"
  slot_lock "$pool" || return 1
  for _ in 1 2 3; do
    lost=no
    for ((i = 1; i <= n; i++)); do
      d="$pool/slot-$i"
      if [[ -d "$d" ]] && ! slot_live "$d"; then
        # Holder-less and young: a claim still being written by someone who broke the lock. Leave it.
        if [[ -f "$d/holder" ]] || [[ -n "$(find "$d" -maxdepth 0 -mmin +1 2>/dev/null)" ]]; then
          tomb="$pool/.stale-$i-$$-$RANDOM"
          slot_pause sweep
          if mv "$d" "$tomb" 2>/dev/null; then rm -rf "$tomb"; fi
        fi
      fi
      if mkdir "$d" 2>/dev/null; then
        slot_pause claim
        # Written aside and hard-linked in (ln fails if a holder exists), so no reader ever sees a
        # half-written holder and no claim overwrites another's.
        if { printf '%s\n%s\n%s\n' "$pid" "$(proc_start "$pid")" "$label" >"$d/.holder-$pid"; } 2>/dev/null &&
          ln "$d/.holder-$pid" "$d/holder" 2>/dev/null; then
          rm -f "$d/.holder-$pid"
          echo "$d"
          rc=0
          break 2
        fi
        rm -f "$d/.holder-$pid" 2>/dev/null || true
        lost=yes # the slot was swept out from under this claim: scan again
      fi
    done
    [[ "$lost" == yes ]] || break
  done
  slot_unlock "$pool"
  return "$rc"
}

# slot_busy POOL N: how many slots of POOL a live process holds.
slot_busy() {
  local pool n=$2 i c=0
  pool="$(slot_root)/$1"
  for ((i = 1; i <= n; i++)); do slot_live "$pool/slot-$i" && c=$((c + 1)); done
  echo "$c"
}

# slot_held: prints the pool (gate or heavy) of the slot an ancestor wrapper holds for this process,
# from the marker it exported; returns 1 when there is none or it is no longer true.
slot_held() {
  local d=${ORCHESTRATE_SLOT_HELD:-} pid=${ORCHESTRATE_SLOT_HOLDER:-}
  [[ -n "$d" && "$pid" =~ ^[0-9]+$ && "$d" == "$(slot_root)"/*/slot-* && -f "$d/holder" ]] || return 1
  [[ "$(sed -n 1p "$d/holder" 2>/dev/null || true)" == "$pid" ]] && slot_live "$d" || return 1
  basename -- "$(dirname -- "$d")"
}

# Exclusive classes (#396): class NAME is a one-slot pool, class-NAME, beside gate and heavy, so
# its holder runs alone among the commands of that class on this host (a shared local database, a
# port, a generator's output). gate-slot.sh holds it with its gate slot. Its re-entrancy marker is
# ORCHESTRATE_CLASS_HELD, "NAME=PID" words, one per class an ancestor wrapper holds.
slot_class_ok() { [[ "$1" =~ ^[a-z0-9][a-z0-9._-]*$ && ${#1} -le 40 ]]; }

# slot_class_held NAME: an ancestor wrapper holds class NAME for this process, and still does.
slot_class_held() {
  local e pid d
  d="$(slot_root)/class-$1/slot-1"
  for e in ${ORCHESTRATE_CLASS_HELD:-}; do
    [[ "${e%%=*}" == "$1" ]] || continue
    pid=${e#*=}
    [[ "$pid" =~ ^[0-9]+$ && "$(sed -n 1p "$d/holder" 2>/dev/null || true)" == "$pid" ]] && slot_live "$d" && return 0
  done
  return 1
}

# slot_holder_desc DIR: "<label> pid <PID>" of a slot's holder, or "a claim in progress".
slot_holder_desc() {
  local pid label
  pid=$(sed -n 1p "$1/holder" 2>/dev/null || true) label=$(sed -n 3p "$1/holder" 2>/dev/null || true)
  if [[ -n "$pid" ]]; then echo "${label:-?} pid $pid"; else echo "a claim in progress"; fi
}

# slot_parked DIR: a heavy build started inside this gate's command is waiting for, or running in,
# the heavy slot (DIR/parked holds its PID, and it is alive). The gate only waits on that build.
slot_parked() {
  local pid
  pid=$(cat "$1/parked" 2>/dev/null || true)
  [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null
}

# slot_busy_unparked POOL N: as slot_busy, without the parked slots.
slot_busy_unparked() {
  local pool n=$2 i c=0
  pool="$(slot_root)/$1"
  for ((i = 1; i <= n; i++)); do
    if slot_live "$pool/slot-$i" && ! slot_parked "$pool/slot-$i"; then c=$((c + 1)); fi
  done
  echo "$c"
}

# slot_release DIR PID: free the slot if PID still holds it.
slot_release() {
  local pid
  [[ -n "${1:-}" && -f "$1/holder" ]] || return 0
  pid=$(sed -n 1p "$1/holder" 2>/dev/null || true)
  [[ "$pid" == "$2" ]] && rm -rf "$1"
  return 0
}

# slot_pause POINT [nowait]: test-only. With SLOT_TEST_PAUSE=POINT[,POINT...]:DIR naming POINT, mark
# DIR/POINT.reached and, unless nowait, wait (bounded, 10 s) for DIR/POINT.go.
# Points: sweep (stale verdict made, before the move), claim (slot dir made, before the holder),
# lockwait (pool lock found busy; never waits), lockbreak (the flock holder judged the pool lock
# dir dead and re-read it, before the removal), bury (the pool lock dir renamed to its tombstone,
# before the tombstone's removal).
slot_pause() {
  local spec=${SLOT_TEST_PAUSE:-} _
  [[ "$spec" == *:* && ",${spec%%:*}," == *",$1,"* ]] || return 0
  touch "${spec#*:}/$1.reached"
  [[ "${2:-}" != nowait ]] || return 0
  for _ in $(seq 1 200); do [[ -e "${spec#*:}/$1.go" ]] && return 0; sleep 0.05 8>&-; done
}

# Waits poll every SLOT_POLL seconds (default 2) up to a deadline; nothing waits unbounded.
slot_sleep() { sleep "${SLOT_POLL:-2}"; }
