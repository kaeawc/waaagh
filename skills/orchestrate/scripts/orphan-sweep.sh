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
#   sim-device-not-booted=<UDID> it runs from a simulator device (.../CoreSimulator/Devices/<UDID>/,
#                               such as an app under test) that `xcrun simctl list devices` does not
#                               show booted; when simctl cannot be read, no such process counts
# Processes spectra knows to daemonize by design are left out. Missing a true orphan is fine;
# naming a live process is not, so a process with evidence is still left out, and written to the
# evidence file as excluded=<reason> (never counted, never in the kill line), when:
#   live-children        it has a live child (spectra's descendants, or a `ps` child): it may be
#                        the parent of live work, such as a nohup'd merge loop running a step
#   group-leader-live    its process group's leader, or (where ps shows it) its session's leader,
#   session-leader-live  is alive and is not itself one of the orphans found here
#   live-session         a live Claude session works in its worktree: a `claude` process, or one
#                        started by claude, has its cwd under that worktree (one bounded `spectra
#                        owner --under` read); the worktree is <x>/.claude/worktrees/<name>,
#                        <worktree root>/<name>, <worktree home>/<repo>/<name>, or <sweep root>/<dir>
#   session-unknown      that `spectra owner` read failed or timed out, so a session could be there
#   live-lane            its cwd is under the worktree of an active lanes.tsv row (lane-claim.sh,
#                        any repository's state dir)
# Every spectra and simctl read is bounded by ORCHESTRATE_ORPHAN_TIMEOUT seconds (default 20).
#
# Usage: orphan-sweep.sh [--repo OWNER/REPO] [--max-count N] [--max-rss-mb M] [--min-age DUR]
#        orphan-sweep.sh kill --evidence FILE
#   --max-count N   a finding at N or more processes (default ORCHESTRATE_ORPHAN_MAX_COUNT, 50)
#   --max-rss-mb M  a finding at M MiB or more of RSS, summed (ORCHESTRATE_ORPHAN_MAX_RSS_MB, 1024)
#   --min-age DUR   leave out processes younger than DUR, a spectra duration such as 10m or 1h30m
#                   (ORCHESTRATE_ORPHAN_MIN_AGE, 10m)
#   kill --evidence FILE   prints, and never runs, the final `kill <pid> ...` line for the owner:
#                   the PIDs of FILE that are not excluded and whose `ps -o lstart= -p PID` still
#                   matches the recorded lstart (a PID reused since the sweep is dropped, with one
#                   "dropped" line on stderr). Exit 0 with the line | 1 when no PID still matches.
# Output (the triage tick prints it as is):
#   host-orphans orphans=<n> rss_mb=<m> top=<command>(<n>),...|-    the five commonest commands
#   host-orphans orphans=unknown                                    spectra missing, failed or hung
#   Past a threshold, two more lines:
#   host-orphans-over <count|rss|count+rss> limit=<N>/<M>mb evidence=<state dir>/orphans-<stamp>.tsv
#   host-orphans-kill <this script> kill --evidence <that file>
#     The literal command for the owner to run after reading the evidence file. It re-checks each
#     start time and prints the `kill` line for the PIDs that still match; the owner runs that.
# The evidence file, <state dir>/orphans-<YYYYMMDDTHHMMSSZ>.tsv, is written only past a threshold
# (the newest 20 are kept): a `# pid ppid start lstart age_s rss_kib command evidence` header
# line, then one tab-separated line per process, by PID: start is UTC ISO 8601, lstart the start
# time exactly as `ps -o lstart= -p PID` printed it at the sweep, trimmed ("-" when ps had none),
# command the full command line, evidence one reason above, after "excluded=<reason> " when left out.
# Exit: 0 below the thresholds | 3 past one | 1 unknown (spectra missing, failed or timed out) | 2 usage
set -euo pipefail
# This script's directory with no subshell or dirname process: every script start pays for it (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"
orch_gh_priority low

bad() { echo "orphan-sweep.sh: $1" >&2; exit 2; }
# proc_lstart PID: its start time as `ps -o lstart= -p PID` prints it, trimmed; empty when it is gone.
proc_lstart() { ps -o lstart= -p "$1" 2>/dev/null | awk 'NF { sub(/^[ \t]+/, ""); sub(/[ \t]+$/, ""); print; exit }' || true; }

# kill --evidence FILE: the final kill line, for the PIDs whose start time still matches. Never kills.
if [[ "${1:-}" == kill ]]; then
  shift
  evf=""
  while (($#)); do
    case "$1" in
      --evidence) [[ $# -ge 2 ]] || bad "--evidence needs a value"; evf=$2; shift 2 ;;
      -h | --help) orch_usage; exit 0 ;;
      *) bad "unknown argument: $1" ;;
    esac
  done
  [[ -n "$evf" ]] || bad "kill needs --evidence FILE"
  [[ -f "$evf" ]] || bad "no such evidence file: $evf"
  keep=()
  while IFS=$'\t' read -r pid _ _ lst _ _ _ why; do
    [[ "$pid" =~ ^[0-9]+$ && "$why" != excluded=* ]] || continue
    cur=$(proc_lstart "$pid")
    if [[ "$lst" != - && "$cur" == "$lst" ]]; then keep+=("$pid"); continue; fi
    echo "orphan-sweep.sh: dropped $pid: started ${cur:-(gone)}, recorded $lst" >&2
  done <"$evf"
  ((${#keep[@]})) || { echo "orphan-sweep.sh: no PID of $evf still has its recorded start time; nothing to kill" >&2; exit 1; }
  echo "kill ${keep[*]}"
  exit 0
fi

repo="" max_n=${ORCHESTRATE_ORPHAN_MAX_COUNT:-50} max_mb=${ORCHESTRATE_ORPHAN_MAX_RSS_MB:-1024}
min_age=${ORCHESTRATE_ORPHAN_MIN_AGE:-10m} to=${ORCHESTRATE_ORPHAN_TIMEOUT:-20}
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
[[ "$to" =~ ^[1-9][0-9]*$ ]] || bad "ORCHESTRATE_ORPHAN_TIMEOUT must be a positive whole number of seconds: $to"

unknown() { echo "host-orphans orphans=unknown"; exit 1; }
resolve() { if [[ -n "$1" && -d "$1" ]]; then (cd "$1" && pwd -P); fi; }

# The sweep roots, resolved (spectra reports resolved working directories); missing ones dropped.
roots=() r="" wtr=""
if r=$(orch_worktree_root 2>/dev/null); then roots+=("$r"); wtr=$r; fi
wt_home=${WAAAGH_WORKTREE_HOME:-${HOME:+$HOME/worktrees.noindex}}
wth=$(resolve "$wt_home")
IFS=: read -r -a temp_roots <<<"${ORCHESTRATE_ORPHAN_ROOTS-$wt_home:${TMPDIR:-}:/private/tmp:/tmp}"
for d in ${temp_roots[@]+"${temp_roots[@]}"}; do
  if [[ -n "$d" && -d "$d" ]]; then roots+=("$(resolve "$d")"); fi
done

orch_spectra_require orphans 2>/dev/null || unknown
spectra_bin=$(orch_spectra_bin)
rc=0
oj=$(orch_timeout "$to" "$spectra_bin" orphans --json --root / --min-age "$min_age" 2>/dev/null) || rc=$?   # exit 3: some found
((rc == 0 || rc == 3)) || unknown
now=$(orch_now)
me=$(id -un)
# One object per process with evidence, by PID, with its worktree (key) for the live-session check.
# A simulator-device process is held as "sim-device:<UDID>" until simctl says whether it is booted.
rows=$(jq -c --arg user "$me" --argjson now "$now" --arg wtr "$wtr" --arg wth "$wth" \
  --rawfile roots <(printf '%s\n' ${roots[@]+"${roots[@]}"}) '
  def first1($root): $root + "/" + (.[($root | length) + 1:] | split("/")[0]);
  ($roots | split("\n") | map(select(length > 0 and . != "/")) | unique) as $r
  | def wtkey: . as $c
      | if $c == "" or $c == "/" then null
        elif ($c | test("/\\.claude/worktrees/[^/]+")) then ($c | capture("^(?<k>.*?/\\.claude/worktrees/[^/]+)").k)
        elif $wtr != "" and ($c | startswith($wtr + "/")) then $c | first1($wtr)
        elif $wth != "" and ($c | startswith($wth + "/")) then $wth + "/" + ($c[($wth | length) + 1:] | split("/")[0:2] | join("/"))
        else ([$r[] | . as $x | select($c | startswith($x + "/"))] | .[0]) as $h | if $h != null then $c | first1($h) else $c end end;
  [.groups | arrays | .[] | .processes | arrays | .[]
     | select((.daemon_by_design // false) | not) | select(.user == $user)
     | (.cwd // "") as $c
     | ((.command_line // "") | [capture("/CoreSimulator/Devices/(?<u>[0-9A-Fa-f-]{36})/") | .u] | .[0]) as $udid
     | ([$r[] | . as $x | select($c | startswith($x + "/"))] | .[0]) as $hit
     | ($hit // ([$c | capture("^(?<p>.+/\\.claude/worktrees)/") | .p] | .[0])) as $hit
     | (if $hit != null then (if .cwd_missing then "cwd-missing-under=" else "cwd-under=" end) + $hit
        elif ((.command_line // "") | test("/RuntimeRoot/")) and ((.command // "") != "launchd_sim") then "sim-runtime-no-launchd_sim"
        elif $udid != null then "sim-device:" + $udid
        else null end) as $ev
     | select($ev != null)
     | (.age_seconds // 0 | floor) as $age
     | {pid, age: $age, start: ($now - $age | todate), rss: (.rss_kib // 0 | floor),
        name: ((.command // .command_line // "?") | split("/") | last),
        line: ((.command_line // .command // "?") | gsub("[\t\n\r]"; " ")), ev: $ev,
        cwd: $c, key: ($c | wtkey), desc: (.descendants // 0), udid: $udid}]
  | unique_by(.pid)' <<<"$oj" 2>/dev/null) || unknown

# Simulator-device processes: an orphan only when simctl shows its device not booted. Unread: none count.
booted="" simok=false
if jq -e 'any(.[]; .ev | startswith("sim-device:"))' <<<"$rows" >/dev/null; then
  if sj=$(orch_timeout "$to" xcrun simctl list devices -j 2>/dev/null) &&
    booted=$(jq -r '.devices | to_entries[] | .value[] | select(.state == "Booted") | .udid' <<<"$sj" 2>/dev/null); then simok=true; fi
fi

# Who is alive: one ps snapshot (children, process group and session leaders; sess is 0 where ps
# cannot show it, as on macOS), the live Claude sessions in the candidates' worktrees, active lanes.
pss=$(ps -A -o pid=,ppid=,pgid=,sess= 2>/dev/null) || unknown
asked=()
while IFS= read -r k; do
  if [[ -n "$k" && -d "$k" ]]; then asked+=("$k"); fi   # a missing directory has nobody in it
done < <(jq -r '[.[].key | strings] | unique[]' <<<"$rows")
holders='[]' ownerok=true
if ((${#asked[@]})); then
  rc=0
  out=$(orch_timeout "$to" "$spectra_bin" owner --under --json "${asked[@]}" 2>/dev/null) || rc=$?
  case "$rc" in 0 | 3 | 4) holders=$(jq -c '.holders | arrays' <<<"$out" 2>/dev/null) || ownerok=false ;; *) ownerok=false ;; esac
  [[ -n "$holders" ]] || holders='[]'
fi
state_root=""
orch_state_root_into state_root
lanes=$(for f in "$state_root"/*/lanes.tsv; do
  [[ -f "$f" ]] || continue
  awk -F'\t' '!/^#/ && NF && $NF !~ /^(done|merged|closed|abandoned)$/ { print $1 }' "$f"
done | while IFS= read -r w; do if [[ -d "$w" ]]; then resolve "$w"; elif [[ -n "$w" ]]; then echo "$w"; fi; done)

rows=$(jq -c --argjson simok "$simok" --argjson ownerok "$ownerok" --argjson holders "$holders" \
  --rawfile booted <(printf '%s\n' "$booted") --rawfile ps <(printf '%s\n' "$pss") \
  --rawfile asked <(printf '%s\n' ${asked[@]+"${asked[@]}"}) --rawfile lanes <(printf '%s\n' "$lanes") '
  def lines: split("\n") | map(select(length > 0));
  def under($x): . == $x or startswith($x + "/");
  def isclaude: (. // "") | split("/") | last == "claude";
  ($booted | lines) as $booted | ($asked | lines) as $asked | ($lanes | lines) as $lanes
  | ([$ps | lines[] | [scan("-?[0-9]+") | tonumber] | select(length >= 3)
      | {pid: .[0], ppid: .[1], pgid: .[2], sess: (.[3] // 0)}]) as $procs
  | (reduce $procs[] as $p ({}; .[$p.pid | tostring] = $p)) as $by
  | (reduce $procs[] as $p ({}; .[$p.ppid | tostring] += 1)) as $kids
  | [$holders[] | select((.command | isclaude) or any(.chain[]?; .command | isclaude)) | .cwd | strings] as $claude
  # The simulator-device rows: evidence when the device is not booted, else dropped.
  | map(if (.ev | startswith("sim-device:")) | not then .
        elif $simok and (.udid as $u | $booted | index($u) | not) then .ev = "sim-device-not-booted=" + .udid
        else empty end)
  | (map({key: (.pid | tostring), value: true}) | from_entries) as $cand
  | def leader($id; $self): $id > 0 and $id != $self and $by[$id | tostring] != null and $cand[$id | tostring] == null;
  map(. as $c | ($by[$c.pid | tostring] // {}) as $p
    | . + {excl: (
        if $c.desc > 0 or ($kids[$c.pid | tostring] // 0) > 0 then "live-children"
        elif leader($p.pgid // 0; $c.pid) then "group-leader-live"
        elif leader($p.sess // 0; $c.pid) then "session-leader-live"
        elif $c.key != null and any($claude[]; under($c.key)) then "live-session"
        elif $c.key != null and ($ownerok | not) and ($asked | index($c.key)) != null then "session-unknown"
        elif any($lanes[]; . as $l | $c.cwd | under($l)) then "live-lane"
        else null end)})' <<<"$rows" 2>/dev/null) || unknown

IFS=$'\t' read -r n kib top < <(jq -r 'map(select(.excl == null)) | [length, (map(.rss) | add // 0),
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
  printf '# pid\tppid\tstart\tlstart\tage_s\trss_kib\tcommand\tevidence\n'
  while IFS=$'\t' read -r pid start age rss line why; do
    lst=$(proc_lstart "$pid")
    printf '%s\t1\t%s\t%s\t%s\t%s\t%s\t%s\n' "$pid" "$start" "${lst:--}" "$age" "$rss" "$line" "$why"
  done < <(jq -r '.[] | [.pid, .start, .age, .rss, .line, ((if .excl then "excluded=\(.excl) " else "" end) + .ev)] | @tsv' <<<"$rows")
} >"$tmp"
mv "$tmp" "$ev"
# Keep the newest 20 evidence files: the names sort by their UTC stamp.
old=("$state"/orphans-*.tsv)
if ((${#old[@]} > 20)); then rm -f -- "${old[@]:0:${#old[@]}-20}"; fi
echo "host-orphans-over $over limit=$max_n/${max_mb}mb evidence=$ev"
echo "host-orphans-kill $here/orphan-sweep.sh kill --evidence $ev"
exit 3
