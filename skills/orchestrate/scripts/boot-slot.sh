#!/usr/bin/env bash
# Run one device boot (a simulator or emulator start) through a host-wide gate (#314): one boot at
# a time, started only once the 1-minute load is below a threshold, and the slot kept for a settle
# time afterwards. Three lanes once booted simulators within the same minute and the load on a
# 16-CPU host went from 25 to 235: each boot starts many runtime processes, and most of them start
# after the boot command has returned. The device-lane count does not bound that; boots per minute
# and the load at each boot do.
#
# Usage: boot-slot.sh [--load-factor F] [--max-booted N] [--max-boots N] [--settle SECONDS]
#                     [--wait SECONDS] [--label TEXT] [--lock-name WHO] -- CMD...
#   --load-factor  start CMD only while the 1-min load is below F x CPUs (default
#                  $ORCHESTRATE_BOOT_LOAD_FACTOR or 3: 48 on 16 CPUs), as host-load.sh reads them
#   --max-booted   also wait while the host has N or more devices booted (simulators and emulators;
#                  default $ORCHESTRATE_BOOT_MAX_BOOTED or 4)
#   --max-boots    also wait while N or more devices booted in spectra's boot window (5 minutes;
#                  default $ORCHESTRATE_BOOT_MAX_RECENT or 3): boots per minute drive the load (#334)
#   Device counts come from host-load.sh's devices rows (spectra, kaeawc/spectra#602); a spectra too
#   old to count devices is named once and the gate falls back to the load alone. When this lane's
#   worktree already has a device booted, a line says so (one booted device per lane); it does not
#   wait for that.
#   --settle       keep the slot this many seconds after CMD succeeds, so the next boot does not
#                  start on top of this one's runtime processes (default $ORCHESTRATE_BOOT_SETTLE or 30)
#   --wait         longest wait for the slot and for the load to fall (default $ORCHESTRATE_BOOT_WAIT
#                  or 900); then exit 75 and the slot is released
#   --lock-name    the caller's device-lock.sh --name (default $ORCHESTRATE_DEVICE_LOCK_NAME): a boot
#                  also waits while a live whole-host claim (`device-lock.sh claim --host`, or a
#                  claim with no --device; #616) is held by someone else, as `device-lock.sh status
#                  --host` reads it: the host-wide <state root>/host-claim.lock whatever the repo,
#                  or ORCHESTRATE_DEVICE_LOCK_DIR's when set (#626). Its files are resolved once
#                  (`device-lock.sh where`) and passed to every poll, so polling makes no repo
#                  lookup (no gh call). The claim is the caller's own, and the boot goes on, when its
#                  name is WHO or its token is $ORCHESTRATE_DEVICE_LOCK_TOKEN (never by holder PID:
#                  sibling lanes share one claude ancestor). A boot waiting on another's claim does not
#                  hold the boot slot, so the claim holder's own boot gets it. When that status
#                  cannot be read, it says so and gates on the load alone.
# CMD is the boot itself (`xcrun simctl boot <udid>`, an emulator start script), not the test run
# that follows. Called from inside a command boot-slot.sh is already running (a matrix script
# wrapped whole, wrapping each boot again), it runs CMD in the slot already held, with no wait.
# A slot whose holder died is reclaimed; nothing is killed, and no device is shut down here.
# Exit: CMD's exit code | 75 not started within --wait | 3 the load could not be read | 2 usage
set -euo pipefail
# This script's directory with no subshell or dirname process: every script start pays for it (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"
# shellcheck source=_slots.sh
source "$here/_slots.sh"

lock_name=${ORCHESTRATE_DEVICE_LOCK_NAME:-}
factor=${ORCHESTRATE_BOOT_LOAD_FACTOR:-3} max_booted=${ORCHESTRATE_BOOT_MAX_BOOTED:-4} max_boots=${ORCHESTRATE_BOOT_MAX_RECENT:-3} settle=${ORCHESTRATE_BOOT_SETTLE:-30} wait_s=${ORCHESTRATE_BOOT_WAIT:-900} label=boot
while (($#)); do
  case "$1" in
    --load-factor) factor=${2:-}; shift 2 ;;
    --max-booted) max_booted=${2:-}; shift 2 ;;
    --max-boots) max_boots=${2:-}; shift 2 ;;
    --settle) settle=${2:-}; shift 2 ;;
    --wait) wait_s=${2:-}; shift 2 ;;
    --label) label=${2:-}; shift 2 ;;
    --lock-name) lock_name=${2:-}; shift 2 ;;
    --) shift; break ;;
    -h | --help) orch_usage; exit 0 ;;
    *) echo "boot-slot.sh: unknown argument: $1 (put the command after --)" >&2; exit 2 ;;
  esac
done
(($#)) || { orch_usage >&2; exit 2; }
[[ "$factor" =~ ^[0-9]+([.][0-9]+)?$ && "$settle" =~ ^[0-9]+$ && "$wait_s" =~ ^[0-9]+$ &&
  "$max_booted" =~ ^[1-9][0-9]*$ && "$max_boots" =~ ^[1-9][0-9]*$ ]] ||
  { echo "boot-slot.sh: bad --load-factor, --max-booted, --max-boots, --settle or --wait" >&2; exit 2; }

# Nested: the marker counts only while that PID still holds that slot.
held=${ORCHESTRATE_BOOT_SLOT_HELD:-}
if [[ -n "$held" && "$held" == "$(slot_root)"/boot/slot-* && -f "$held/holder" ]] &&
  [[ "$(sed -n 1p "$held/holder" 2>/dev/null || true)" == "${ORCHESTRATE_BOOT_SLOT_HOLDER:-}" ]] && slot_live "$held"; then
  echo "boot-slot: already inside a boot slot; running in it" >&2
  exec "$@"
fi

# This lane's worktree, so host-load.sh's devices-root row counts the devices it started.
lane_wt=$(git rev-parse --show-toplevel 2>/dev/null) || lane_wt=""
said_old=no said_own=no
# over_limit: host-load.sh's load and devices rows. Prints why the boot must wait and returns 0
# while it must, 1 when it may go, 3 when there is no load reading.
over_limit() {
  local rows load cpus booted recent window own
  rows=$(orch_run host-load.sh --top 0 ${lane_wt:+--worktree-root "$lane_wt"} 2>/dev/null || true)
  read -r load cpus < <(awk -F'\t' '$1 == "load" { print $2, $3 + 0 }' <<<"$rows") || true
  [[ "${load:-}" =~ ^[0-9]+([.][0-9]+)?$ && "${cpus:-}" =~ ^[1-9][0-9]*$ ]] || return 3
  read -r booted recent window < <(awk -F'\t' '$1 == "devices" { print $2, $3, $4 }' <<<"$rows") || true
  own=$(awk -F'\t' '$1 == "devices-root" { n += $3 } END { print n + 0 }' <<<"$rows")
  if [[ -z "${booted:-}" && $said_old == no ]]; then
    echo "boot-slot: spectra reports no device counts (update it for kaeawc/spectra#602); gating on the load alone" >&2; said_old=yes
  fi
  if ((own > 0)) && [[ $said_own == no ]]; then
    echo "boot-slot: this lane already has $own device(s) booted: keep one booted device per lane; shut it down before booting another" >&2; said_own=yes
  fi
  if awk -v l="$load" -v c="$cpus" -v f="$factor" 'BEGIN { exit !(l + 0 >= f * c) }'; then
    awk -v l="$load" -v c="$cpus" -v f="$factor" 'BEGIN { printf "the load to fall (%s, limit %.1f)\n", l, f * c }'; return 0
  fi
  if [[ -n "${booted:-}" ]] && ((booted >= max_booted)); then echo "a device to shut down ($booted booted, max $max_booted)"; return 0; fi
  if [[ -n "${recent:-}" ]] && ((recent >= max_boots)); then echo "recent boots to settle ($recent in ${window}s, max $max_boots)"; return 0; fi
  return 1
}
lock_token=${ORCHESTRATE_DEVICE_LOCK_TOKEN:-}
# The lock files, resolved once (#626): a repo lookup may call gh, and the loop polls. A
# device-lock.sh that cannot say leaves each poll to resolve them itself.
lock_at=()
if where=$(orch_run device-lock.sh where); then
  lp=$(sed -n 's/^path //p' <<<"$where") hp=$(sed -n 's/^host //p' <<<"$where")
  if [[ -n "$lp" && -n "$hp" ]]; then lock_at=(--path "$lp" --host-path "$hp"); fi
fi
# host_claimed: prints why and returns 0 while someone else holds a live whole-host device lock.
# The caller's own claim (by name or token) does not hold its boots. Not by holder PID: lanes are
# subagents of one claude process, so a shared ancestor would make every lane's claim its own.
host_claimed() {
  local st who
  if ! st=$(orch_run device-lock.sh status --host ${lock_at[@]+"${lock_at[@]}"} ${lock_token:+--token "$lock_token"} 2>/dev/null); then
    echo "boot-slot: device-lock.sh status --host failed; not gating on a whole-host claim" >&2; return 1
  fi
  [[ "$st" == "held name="*" live=yes"* ]] || return 1
  [[ "$st" != *" own=yes" ]] || return 1
  who=${st#held name=}; who=${who%% pid=*}
  [[ "$who" != "$lock_name" ]] || return 1
  echo "the whole-host device claim of $who to end (device-lock.sh claim --host)"
}
# wait_for WHY [TIMEOUT-TEXT]: says WHY once, sleeps a poll; exit 75 once --wait has passed.
wait_for() {
  (($(date +%s) < deadline)) || { echo "boot-slot: ${2:-still waiting for $1} after ${wait_s}s" >&2; exit 75; }
  [[ "$said" == "$1" ]] || { echo "boot-slot: waiting for $1" >&2; said=$1; }
  slot_sleep
}

deadline=$(($(date +%s) + wait_s)) slot="" said=no
trap 'slot_release "$slot" $$' EXIT
# Another's whole-host claim is waited on without the slot (#616): a boot holding the slot while
# it waits would keep the claim holder's own boot out. It is checked before the slot is taken, and
# again once the load admits; a claim that came in between releases the slot.
while :; do
  if [[ -z "$slot" ]]; then
    if reading=$(host_claimed); then wait_for "$reading"; continue; fi
    if ! slot=$(slot_try boot 1 $$ "$label"); then slot=""; wait_for "another lane's boot to settle" "another boot holds the slot"; continue; fi
  fi
  rc=0
  reading=$(over_limit) || rc=$?
  ((rc != 3)) || { echo "boot-slot: the host load could not be read (host-load.sh); not booting blind" >&2; exit 3; }
  if ((rc == 0)); then wait_for "$reading"; continue; fi
  if reading=$(host_claimed); then slot_release "$slot" $$; slot=""; wait_for "$reading"; continue; fi
  break
done

export ORCHESTRATE_BOOT_SLOT_HELD="$slot" ORCHESTRATE_BOOT_SLOT_HOLDER=$$
rc=0
"$@" || rc=$?
# A failed boot started nothing worth waiting for.
((rc != 0 || settle == 0)) || sleep "$settle"
exit "$rc"
