#!/usr/bin/env bash
# Host-wide sweep for orphaned processes (#562). Read-only: it never kills, and it adds no kill path.
# One `spectra orphans --root /` read lists every process whose parent is gone (PPID 1). Most of
# those are this user's launchd services and apps, so a process of this user counts only with
# evidence that a lane, a test or a simulator left it behind:
#   cwd-under=<root>            its working directory is below a sweep root (not the root itself):
#                               this repository's lane worktree root (orch_worktree_root), every
#                               repository's (WAAAGH_WORKTREE_HOME, default ~/worktrees.noindex, and
#                               any <checkout>/.claude/worktrees), then $TMPDIR, /private/tmp and
#                               /tmp (test temp dirs, agent scratchpads). ORCHESTRATE_ORPHAN_ROOTS
#                               (colon-separated) replaces WAAAGH_WORKTREE_HOME and the temp roots.
#   cwd-missing-under=<root>    the same, and that directory has been deleted since
#   sim-runtime-no-launchd_sim  it runs from an iOS simulator runtime (a .../RuntimeRoot/... path),
#                               whose processes are children of that device's launchd_sim: with
#                               PPID 1, that launchd_sim is gone
# Processes spectra knows to daemonize by design are left out.
#
# Usage: orphan-sweep.sh [--repo OWNER/REPO] [--max-count N] [--max-rss-mb M] [--min-age DUR]
#   --max-count N   a finding at N or more processes (default ORCHESTRATE_ORPHAN_MAX_COUNT, 50)
#   --max-rss-mb M  a finding at M MiB or more of RSS, summed (ORCHESTRATE_ORPHAN_MAX_RSS_MB, 1024)
#   --min-age DUR   leave out processes younger than DUR, a spectra duration such as 10m or 1h30m
#                   (ORCHESTRATE_ORPHAN_MIN_AGE, 10m)
# Output (the triage tick prints it as is):
#   host-orphans orphans=<n> rss_mb=<m> top=<command>(<n>),...|-    the five commonest commands
#   host-orphans orphans=unknown                                    spectra missing or failed
#   Past a threshold, two more lines:
#   host-orphans-over <count|rss|count+rss> limit=<N>/<M>mb evidence=<state dir>/orphans-<stamp>.tsv
#   host-orphans-kill kill <pid> <pid> ...
#     The literal command for the owner to run after reading the evidence file, with every PID of
#     that file and no other. The sweep never runs it; a PID can be reused, so the owner checks
#     each start time first (ps -o lstart= -p <pid>).
# The evidence file, <state dir>/orphans-<YYYYMMDDTHHMMSSZ>.tsv, is written only past a threshold
# (the newest 20 are kept): a `# pid ppid start age_s rss_kib command evidence` header line, then
# one tab-separated line per process, by PID: start is UTC ISO 8601, command the full command line.
# Exit: 0 below the thresholds | 3 past one | 1 unknown (spectra missing or failed) | 2 usage
set -euo pipefail
# This script's directory with no subshell or dirname process: every script start pays for it (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"
orch_gh_priority low

bad() { echo "orphan-sweep.sh: $1" >&2; exit 2; }
repo="" max_n=${ORCHESTRATE_ORPHAN_MAX_COUNT:-50} max_mb=${ORCHESTRATE_ORPHAN_MAX_RSS_MB:-1024}
min_age=${ORCHESTRATE_ORPHAN_MIN_AGE:-10m}
while (($#)); do
  case "$1" in
    --repo) [[ $# -ge 2 ]] || bad "--repo needs a value"; repo=$2; shift 2 ;;
    --max-count) [[ $# -ge 2 ]] || bad "--max-count needs a value"; max_n=$2; shift 2 ;;
    --max-rss-mb) [[ $# -ge 2 ]] || bad "--max-rss-mb needs a value"; max_mb=$2; shift 2 ;;
    --min-age) [[ $# -ge 2 ]] || bad "--min-age needs a value"; min_age=$2; shift 2 ;;
    -h | --help) orch_usage; exit 0 ;;
    *) bad "unknown argument: $1" ;;
  esac
done
[[ "$max_n" =~ ^[1-9][0-9]*$ ]] || bad "--max-count must be a positive whole number: $max_n"
[[ "$max_mb" =~ ^[1-9][0-9]*$ ]] || bad "--max-rss-mb must be a positive whole number: $max_mb"
[[ "$min_age" =~ ^([0-9]+(\.[0-9]+)?(ns|us|ms|s|m|h))+$ ]] || bad "--min-age must be a duration such as 10m: $min_age"

unknown() { echo "host-orphans orphans=unknown"; exit 1; }

# The sweep roots, resolved (spectra reports resolved working directories); missing ones dropped.
roots=() r=""
if r=$(orch_worktree_root 2>/dev/null); then roots+=("$r"); fi
wt_home=${WAAAGH_WORKTREE_HOME:-${HOME:+$HOME/worktrees.noindex}}
IFS=: read -r -a temp_roots <<<"${ORCHESTRATE_ORPHAN_ROOTS-$wt_home:${TMPDIR:-}:/private/tmp:/tmp}"
for d in ${temp_roots[@]+"${temp_roots[@]}"}; do
  if [[ -n "$d" && -d "$d" ]]; then roots+=("$(cd "$d" && pwd -P)"); fi
done

orch_spectra_require orphans 2>/dev/null || unknown
rc=0
oj=$(orch_spectra orphans --json --root / --min-age "$min_age" 2>/dev/null) || rc=$?   # exit 3: some found
((rc == 0 || rc == 3)) || unknown
now=$(orch_now)
me=$(id -un)
# One object per process with evidence, by PID.
rows=$(jq -c --arg user "$me" --argjson now "$now" --rawfile roots <(printf '%s\n' ${roots[@]+"${roots[@]}"}) '
  ($roots | split("\n") | map(select(length > 0 and . != "/")) | unique) as $r
  | [.groups | arrays | .[] | .processes | arrays | .[]
     | select((.daemon_by_design // false) | not) | select(.user == $user)
     | (.cwd // "") as $c
     | ([$r[] | . as $x | select($c | startswith($x + "/"))] | .[0]) as $hit
     | ($hit // ([$c | capture("^(?<p>.+/\\.claude/worktrees)/") | .p] | .[0])) as $hit
     | (if $hit != null then (if .cwd_missing then "cwd-missing-under=" else "cwd-under=" end) + $hit
        elif ((.command_line // "") | test("/RuntimeRoot/")) and ((.command // "") != "launchd_sim") then "sim-runtime-no-launchd_sim"
        else null end) as $ev
     | select($ev != null)
     | (.age_seconds // 0 | floor) as $age
     | {pid, age: $age, start: ($now - $age | todate), rss: (.rss_kib // 0 | floor),
        name: ((.command // .command_line // "?") | split("/") | last),
        line: ((.command_line // .command // "?") | gsub("[\t\n\r]"; " ")), ev: $ev}]
  | unique_by(.pid)' <<<"$oj" 2>/dev/null) || unknown

IFS=$'\t' read -r n kib top < <(jq -r '[length, (map(.rss) | add // 0),
  (group_by(.name) | map({k: .[0].name, c: length}) | sort_by(-.c, .k) | .[0:5]
   | if length == 0 then "-" else map("\(.k)(\(.c))") | join(",") end)] | @tsv' <<<"$rows")
echo "host-orphans orphans=$n rss_mb=$((kib / 1024)) top=$top"

over=""
if ((n >= max_n)); then over=count; fi
if ((kib >= max_mb * 1024)); then over=${over:+$over+}rss; fi
[[ -n "$over" ]] || exit 0

repo=$(orch_repo "$repo")
state=$(orch_state_dir "$repo")
iso=$(orch_iso "$now")
stamp=${iso//[-:]/}
ev="$state/orphans-$stamp.tsv"
tmp=$(mktemp "$ev.XXXXXX")
{
  printf '# pid\tppid\tstart\tage_s\trss_kib\tcommand\tevidence\n'
  jq -r '.[] | [.pid, 1, .start, .age, .rss, .line, .ev] | @tsv' <<<"$rows"
} >"$tmp"
mv "$tmp" "$ev"
# Keep the newest 20 evidence files: the names sort by their UTC stamp.
old=("$state"/orphans-*.tsv)
if ((${#old[@]} > 20)); then rm -f -- "${old[@]:0:${#old[@]}-20}"; fi
echo "host-orphans-over $over limit=$max_n/${max_mb}mb evidence=$ev"
echo "host-orphans-kill kill $(jq -r 'map(.pid) | join(" ")' <<<"$rows")"
exit 3
