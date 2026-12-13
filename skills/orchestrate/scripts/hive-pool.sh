#!/usr/bin/env bash
# Hive pool (#718): one weighted fair share of the Hive account's running-session slots across
# every orchestrator on the account. Each orchestrator publishes its demand once a tick (beat); the
# share is computed from those beats and the running count Hive reports, never from local launch
# records. Doctrine: skills/orchestrate/hive-pool.md.
#
# Usage: hive-pool.sh <command> [--repo OWNER/REPO] [options] [--pool DIR]
#   beat --repo O/R --demand N
#             write or replace this repository's line `<repo><TAB>demand=<n><TAB>beat=<iso>` in
#             <pool>/demand, under a flock on <pool>/demand.lock (temp file + mv). N: the issues
#             engine-route.sh would give Hive with unlimited slots, plus PRs waiting on a Hive repair.
#   share  (--workers FILE | --running SPEC)
#             one line per repository with a beat or a running worker, highest share first:
#             `<repo> share=<s> demand=<d> running=<r>` (demand 0 when its beat is stale)
#   free   --repo O/R (--workers FILE | --running SPEC)
#             one number: max(0, min(share - running_repo, cap - reserve - running_total))
#   report [--repo O/R] (--workers FILE | --running SPEC)
#             one line: `hive: running X/CAP (repoA n, repoB m) share repoA a repoB b free <repo> f`
#             (the running and share lists sorted by count, highest first; `free` only with --repo)
#   --workers  a saved `hive_workers` answer (the orchestrator calls the MCP tool and saves its
#              text; a script cannot). Worker lines are `[STATE] title — session — owner/repo@branch
#              — age`; IDLE, FAILED, ENDED, ARCHIVED, STOPPED, CANCELLED, COMPLETED, DONE and ERROR
#              do not count, every other state (RUNNING, starting, waiting, need input) does. The
#              total is the larger of the lines counted and the header's `N need input · ... · M
#              running` (N + M): a list cut by its limit still gives the right total.
#   --running  owner/repo=N[,owner/repo=N...]: the running counts, instead of --workers
#   --pool     the pool directory; default $ORCHESTRATE_HIVE_POOL, else <state root>/hive-pool
# Pool files (all optional): hive-cap (one number, default 15), hive-reserve (default 1, kept for
#   the owner's own workers), hive-weights (`owner/repo weight` lines, weight > 0, default 1; `#`
#   comments and blank lines skipped).
# Share: the pool is cap - reserve, split by weighted max-min fairness among the repositories whose
#   last beat has demand >= 1 and is at most 30 minutes old (older, or demand 0: share 0). Each of
#   them gets 1 first (higher weight, then name, first when the pool is smaller than their number);
#   then one slot at a time goes to the one with the lowest (share + 1) / weight (ties: higher
#   weight, then name) that is still below its demand. No share exceeds its demand. Repository names
#   are compared and printed in lower case.
# Env: ORCHESTRATE_HIVE_POOL, ORCHESTRATE_HIVE_POOL_LOCK_WAIT (seconds, default 30),
#      ORCHESTRATE_STATE_DIR, ORCHESTRATE_NOW (tests only)
# Exit: 0 ok | 2 usage, or a bad hive-cap, hive-reserve or hive-weights | 3 the lock could not be
#       taken or the beat could not be written
set -euo pipefail
# This script's directory with no subshell or dirname process: every script start pays for it (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"

usage_err() { echo "hive-pool.sh: $1" >&2; exit 2; }
case "${1:-}" in
  -h | --help) orch_usage; exit 0 ;;
  beat | share | free | report) cmd=$1; shift ;;
  *) echo "hive-pool.sh: unknown command: ${1:-<none>}" >&2; orch_usage >&2; exit 2 ;;
esac
repo="" demand="" workers="" running="" running_set=no pool=""
while (($#)); do
  case "$1" in
    --repo) repo=${2:-}; shift 2 ;;
    --demand) demand=${2:-}; shift 2 ;;
    --workers) workers=${2:-}; shift 2 ;;
    --running) running=${2:-}; running_set=yes; shift 2 ;;
    --pool) pool=${2:-}; shift 2 ;;
    -h | --help) orch_usage; exit 0 ;;
    *) echo "hive-pool.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done

repo_re='^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$'
max_n=1000 # the largest cap, reserve, demand or running count taken from outside
[[ -z "$repo" || "$repo" =~ $repo_re ]] || usage_err "--repo takes OWNER/REPO, not: $repo"
if [[ "$cmd" == beat ]]; then
  [[ -n "$repo" ]] || usage_err "beat needs --repo OWNER/REPO"
  # Bounded before any arithmetic: a number past 64 bits would wrap to a negative demand (#718 review).
  [[ "$demand" =~ ^[0-9]{1,4}$ ]] && ((10#$demand <= max_n)) || usage_err "beat needs --demand N (a whole number up to $max_n)"
  [[ -z "$workers" && "$running_set" == no ]] || usage_err "beat takes no --workers or --running"
else
  [[ -z "$demand" ]] || usage_err "--demand is for beat only"
  [[ "$cmd" != free || -n "$repo" ]] || usage_err "free needs --repo OWNER/REPO"
  if [[ -n "$workers" && "$running_set" == yes ]]; then usage_err "give --workers or --running, not both"; fi
  [[ -n "$workers" || "$running_set" == yes ]] || usage_err "$cmd needs --workers FILE (a saved hive_workers answer) or --running OWNER/REPO=N,..."
  [[ -z "$workers" || -r "$workers" ]] || usage_err "cannot read $workers"
  if [[ "$running_set" == yes && -n "$running" ]]; then
    IFS=, read -r -a pairs <<<"$running"
    for p in "${pairs[@]}"; do
      [[ "$p" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+=([0-9]{1,4})$ ]] && ((10#${BASH_REMATCH[1]} <= max_n)) ||
        usage_err "--running takes OWNER/REPO=N,... with N up to $max_n, not: $p"
    done
  fi
fi
repo=$(tr '[:upper:]' '[:lower:]' <<<"$repo")

if [[ -z "$pool" ]]; then
  pool=${ORCHESTRATE_HIVE_POOL:-}
  [[ -n "$pool" ]] || { orch_state_root_into pool; pool="$pool/hive-pool"; }
fi

if [[ "$cmd" == beat ]]; then
  mkdir -p "$pool" 2>/dev/null || { echo "hive-pool.sh: cannot create $pool" >&2; exit 3; }
  { exec 9>>"$pool/demand.lock"; } 2>/dev/null || { echo "hive-pool.sh: cannot open $pool/demand.lock" >&2; exit 3; }
  perl -MFcntl=:flock -e '$SIG{ALRM} = sub { exit 1 }; alarm($ENV{ORCHESTRATE_HIVE_POOL_LOCK_WAIT} || 30); open(my $f, ">&=", 9) or exit 1; flock($f, LOCK_EX) or exit 1' ||
    { echo "hive-pool.sh: another beat holds $pool/demand.lock; nothing written" >&2; exit 3; }
  at=""; orch_iso_into at "$(orch_now)"
  tmp="$pool/demand.tmp.$$"
  {
    [[ ! -f "$pool/demand" ]] || awk -F'\t' -v r="$repo" 'tolower($1) != r' "$pool/demand"
    printf '%s\tdemand=%d\tbeat=%s\n' "$repo" "$((10#$demand))" "$at"
  } >"$tmp" 2>/dev/null && mv "$tmp" "$pool/demand" ||
    { rm -f "$tmp"; echo "hive-pool.sh: cannot write $pool/demand" >&2; exit 3; }
  echo "beat $repo demand=$((10#$demand)) at $at"
  exit 0
fi

# one_number FILE DEFAULT NAME: the file's one whole number, or DEFAULT with no file.
one_number() {
  local v
  if [[ ! -f "$1" ]]; then echo "$2"; return; fi
  v=$(sed -e 's/#.*//' -e 's/[[:space:]]//g' "$1" | grep -v '^$' || true)
  [[ "$v" =~ ^[0-9]{1,4}$ ]] && ((10#$v <= max_n)) || usage_err "$1: $3 must be one whole number up to $max_n, not: ${v:-<empty>}"
  echo "$((10#$v))"
}
cap=$(one_number "$pool/hive-cap" 15 hive-cap)
reserve=$(one_number "$pool/hive-reserve" 1 hive-reserve)
weights=""
if [[ -f "$pool/hive-weights" ]]; then
  weights=$(sed -e 's/\r$//' -e 's/#.*//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's/[[:space:]][[:space:]]*/ /g' "$pool/hive-weights" | grep -v '^$' || true)
  while read -r w_repo w_val w_more; do
    [[ -n "$w_repo" ]] || continue
    [[ "$w_repo" =~ $repo_re && "$w_val" =~ ^[0-9]+(\.[0-9]+)?$ && -z "$w_more" ]] && awk -v w="$w_val" 'BEGIN { exit !(w > 0) }' ||
      usage_err "$pool/hive-weights: a line is \`owner/repo weight\` with weight > 0, not: $w_repo $w_val $w_more"
  done <<<"$weights"
fi

# Running counts as `repo<TAB>n` lines plus one `=<TAB>total` line.
if [[ -n "$workers" ]]; then
  counts=$(awk -F' — ' '
    /^[0-9]+ need input/ {
      for (i = 1; i <= split($0, part, "·"); i++) {
        s = part[i]; gsub(/^[[:space:]]+|[[:space:]]+$/, "", s)
        if (s ~ /^[0-9]+ need input$/ || s ~ /^[0-9]+ running$/) head += s + 0
      }
      next
    }
    /^\[[^]]+\]/ {
      st = toupper(substr($0, 2, index($0, "]") - 2))
      if (st ~ /^(IDLE|FAILED|ENDED|ARCHIVED|STOPPED|CANCELLED|CANCELED|COMPLETED|DONE|ERROR)$/) next
      if (NF < 4) next
      r = tolower($(NF - 1)); sub(/@.*/, "", r); gsub(/^[[:space:]]+|[[:space:]]+$/, "", r)
      if (r !~ /^[a-z0-9._-]+\/[a-z0-9._-]+$/) next
      n[r]++; listed++
    }
    END { for (r in n) printf "%s\t%d\n", r, n[r]; printf "=\t%d\n", (head > listed ? head : listed) }' "$workers")
else
  counts=$(tr ',' '\n' <<<"$running" | awk -F= 'NF == 2 { r = tolower($1); n[r] += $2; t += $2 }
    END { for (r in n) printf "%s\t%d\n", r, n[r]; printf "=\t%d\n", t }')
fi
demand_lines=""
[[ ! -f "$pool/demand" ]] || demand_lines=$(cat "$pool/demand")

jq -rn --arg cmd "$cmd" --arg repo "$repo" --argjson cap "$cap" --argjson reserve "$reserve" \
  --argjson now "$(orch_now)" --arg counts "$counts" --arg demand "$demand_lines" --arg weights "$weights" '
  def lines: split("\n") | map(sub("\r$"; "")) | map(select(length > 0));
  ([$cap - $reserve, 0] | max) as $P
  | (reduce ($weights | lines[] | split(" ") | map(select(length > 0))) as $w ({}; .[$w[0] | ascii_downcase] = ($w[1] | tonumber))) as $wt
  | (reduce ($counts | lines[] | split("\t")) as $c ({}; .[$c[0]] = ($c[1] | tonumber))) as $cnt
  | ($cnt["="] // 0) as $total
  | ($cnt | del(.["="])) as $run
  # The last beat of each repository; a line that does not parse is skipped.
  | (reduce ($demand | lines[] | split("\t") | select(length == 3)
        | select((.[1] | test("^demand=[0-9]+$")) and (.[2] | startswith("beat="))) | . as $l
        | ($l[2] | ltrimstr("beat=") | try fromdateiso8601 catch null) as $t | select($t != null)
        | {repo: ($l[0] | ascii_downcase), demand: ($l[1] | ltrimstr("demand=") | tonumber), at: $t})
      as $b ({}; .[$b.repo] = $b)) as $beats
  | [$beats[] | select(.demand >= 1 and ($now - .at) <= 1800) | . + {weight: ($wt[.repo] // 1)}] as $act
  | (reduce $act[] as $a ({}; .[$a.repo] = $a.demand)) as $dem
  | ($act | sort_by(-.weight, .repo)) as $ord
  | (reduce range(0; [$P, ($ord | length)] | min) as $i ({}; .[$ord[$i].repo] = 1)) as $floor
  # One slot per pass, and never more passes than slots anyone still wants.
  | (reduce range(0; [([$P - ($floor | length), ([$act[].demand] | add // 0) - ($floor | length)] | min), 0] | max) as $_ ($floor;
      . as $s
      | [$act[] | select(($s[.repo] // 0) < .demand)
          | {repo, weight, k: ((($s[.repo] // 0) + 1) / .weight)}] as $cand
      | if ($cand | length) == 0 then .
        else ($cand | sort_by(.k, -.weight, .repo) | .[0].repo) as $pick | .[$pick] = (($s[$pick] // 0) + 1) end)) as $share
  | def free($r): [0, ([(($share[$r] // 0) - ($run[$r] // 0)), ($P - $total)] | min)] | max;
    def bycount($o): $o | to_entries | map(select(.value > 0)) | sort_by(-.value, .key);
    if $cmd == "free" then free($repo)
    elif $cmd == "share" then
      ([$share, $run, $beats | keys[]] | unique) as $all
      | $all | map({repo: ., s: ($share[.] // 0)}) | sort_by(-.s, .repo)[]
      | "\(.repo) share=\(.s) demand=\($dem[.repo] // 0) running=\($run[.repo] // 0)"
    else
      (bycount($run) | map("\(.key) \(.value)") | join(", ")) as $rl
      | (bycount($share) | map("\(.key) \(.value)") | join(" ")) as $sl
      | "hive: running \($total)/\($cap)" + (if $rl == "" then "" else " (\($rl))" end)
        + " share " + (if $sl == "" then "none" else $sl end)
        + (if $repo == "" then "" else " free \($repo) \(free($repo))" end)
    end'
