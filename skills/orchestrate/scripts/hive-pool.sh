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
#             one number: max(0, min(share - running_repo, cap - reserve - running_total)); 0 while
#             a `full` backoff is on
#   report [--repo O/R] (--workers FILE | --running SPEC)
#             one line: `hive: running X/CAP (repoA n, repoB m) share repoA a repoB b free <repo> f`
#             (the running and share lists sorted by count, highest first; `free` only with --repo),
#             ending ` full until <iso>` while a `full` backoff is on
#   full [--for SECONDS]
#             a launch was answered "Session limit reached": every orchestrator using this pool
#             gets free 0 and take 4 for SECONDS (1 to 3600, default 600, about one tick). An
#             earlier end never shortens a later one. Prints `full until <iso>`.
#   take   --repo O/R (--workers FILE | --running SPEC)
#             before one Hive launch: under the pool lock, take a launch token and print its path.
#             Refused (exit 4) while a `full` backoff is on or free is 0, counting as running for
#             this repository every launch of the last 60 s and every token held longer (one dated
#             after now, from a clock stepped back or another host's skew, counts and is kept, and
#             one more than 300 s after now is restamped now);
#             refused (exit 5) when 20 launches were taken in the last 60 s (the pacer: Hive allows
#             20 a minute on the account). Each take is recorded as a launch in <pool>/launches.
#   release --token PATH
#             when the launch returns, whatever its answer: drop the token take printed. A token
#             not released expires 300 s after its take.
#   --workers  a saved `hive_workers` answer (the orchestrator calls the MCP tool and saves its
#              text; a script cannot). Worker lines are `[STATE] title — session — owner/repo@branch
#              — age`; IDLE, FAILED, ENDED, ARCHIVED, STOPPED, CANCELLED, COMPLETED, DONE and ERROR
#              do not count, every other state (RUNNING, starting, waiting, need input) does. The
#              total is the larger of the lines counted and the header's `N need input · ... · M
#              running` (N + M): a list cut by its limit still gives the right total.
#   --running  owner/repo=N[,owner/repo=N...]: the running counts, instead of --workers
#   --pool     the pool directory; default $ORCHESTRATE_HIVE_POOL, else <state root>/hive-pool
# Numbers: cap, reserve, demand and every running count are whole numbers up to 1000; a larger one
#   exits 2.
# Pool files (all optional): hive-cap (one number, default 15), hive-reserve (default 1, kept for
#   the owner's own workers), hive-weights (`owner/repo weight` lines, weight > 0, default 1; `#`
#   comments and blank lines skipped). Written by this script: demand (beat), full (`until=<epoch>`),
#   launches (`<epoch><TAB><repo>`, the last 60 s), launch/tok-* (tokens: `<repo> <epoch>`). full,
#   launches and the tokens are written under _slots.sh's slot_lock on the pool directory, each
#   file through a temp file and mv.
# Share: the pool is cap - reserve, split by weighted max-min fairness among the repositories whose
#   last beat has demand >= 1 and is at most 30 minutes old (older, or demand 0: share 0). Each of
#   them gets 1 first (higher weight, then name, first when the pool is smaller than their number);
#   then one slot at a time goes to the one with the lowest (share + 1) / weight (ties: higher
#   weight, then name) that is still below its demand. No share exceeds its demand. Repository names
#   are compared and printed in lower case.
# Env: ORCHESTRATE_HIVE_POOL, ORCHESTRATE_HIVE_POOL_LOCK_WAIT (seconds, default 30),
#      ORCHESTRATE_STATE_DIR, ORCHESTRATE_NOW (tests only)
# Exit: 0 ok | 2 usage, or a bad hive-cap, hive-reserve or hive-weights | 3 the lock could not be
#       taken or the beat, full, launches or token could not be written | 4 take: no free slot
#       (the share is used, the account is full, or a `full` backoff is on) | 5 take: the pacer,
#       20 launches in the last 60 s
set -euo pipefail
# This script's directory with no subshell or dirname process: every script start pays for it (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"
# shellcheck source=_slots.sh
source "$here/_slots.sh"

usage_err() { echo "hive-pool.sh: $1" >&2; exit 2; }
case "${1:-}" in
  -h | --help) orch_usage; exit 0 ;;
  beat | share | free | report | full | take | release) cmd=$1; shift ;;
  *) echo "hive-pool.sh: unknown command: ${1:-<none>}" >&2; orch_usage >&2; exit 2 ;;
esac
repo="" demand="" workers="" running="" running_set=no pool="" for_s="" token=""
while (($#)); do
  case "$1" in
    --repo) repo=${2:-}; shift 2 ;;
    --demand) demand=${2:-}; shift 2 ;;
    --workers) workers=${2:-}; shift 2 ;;
    --running) running=${2:-}; running_set=yes; shift 2 ;;
    --pool) pool=${2:-}; shift 2 ;;
    --for) for_s=${2:-}; shift 2 ;;
    --token) token=${2:-}; shift 2 ;;
    -h | --help) orch_usage; exit 0 ;;
    *) echo "hive-pool.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done

repo_re='^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$'
max_n=1000 # the largest cap, reserve, demand or running count taken from outside
[[ -z "$repo" || "$repo" =~ $repo_re ]] || usage_err "--repo takes OWNER/REPO, not: $repo"
[[ -z "$for_s" || "$cmd" == full ]] || usage_err "--for is for full only"
[[ -z "$token" || "$cmd" == release ]] || usage_err "--token is for release only"
if [[ "$cmd" == full || "$cmd" == release ]]; then
  [[ -z "$repo" && -z "$demand" && -z "$workers" && "$running_set" == no ]] || usage_err "$cmd takes no --repo, --demand, --workers or --running"
  if [[ "$cmd" == full ]]; then
    for_s=${for_s:-600}
    [[ "$for_s" =~ ^[0-9]{1,4}$ ]] && ((10#$for_s >= 1 && 10#$for_s <= 3600)) || usage_err "--for takes seconds, 1 to 3600, not: $for_s"
  fi
  [[ "$cmd" != release || -n "$token" ]] || usage_err "release needs --token PATH (what take printed)"
elif [[ "$cmd" == beat ]]; then
  [[ -n "$repo" ]] || usage_err "beat needs --repo OWNER/REPO"
  # Bounded before any arithmetic: a number past 64 bits would wrap to a negative demand (#718 review).
  [[ "$demand" =~ ^[0-9]{1,4}$ ]] && ((10#$demand <= max_n)) || usage_err "beat needs --demand N (a whole number up to $max_n)"
  [[ -z "$workers" && "$running_set" == no ]] || usage_err "beat takes no --workers or --running"
else
  [[ -z "$demand" ]] || usage_err "--demand is for beat only"
  [[ "$cmd" != free && "$cmd" != take || -n "$repo" ]] || usage_err "$cmd needs --repo OWNER/REPO"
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

# The launch and backoff state: under slot_lock on the pool directory, released on exit (#725).
pool_lock() {
  mkdir -p "$pool/launch" 2>/dev/null || { echo "hive-pool.sh: cannot create $pool/launch" >&2; exit 3; }
  slot_lock "$pool" || { echo "hive-pool.sh: another orchestrator holds $pool/.lock; nothing written" >&2; exit 3; }
  trap 'slot_unlock "$pool"' EXIT
}
# put FILE: stdin to FILE through a temp file and mv; exit 3 when it cannot be written.
put() {
  local tmp="$1.tmp.$$"
  { cat >"$tmp" && mv "$tmp" "$1"; } 2>/dev/null || { rm -f "$tmp"; echo "hive-pool.sh: cannot write $1" >&2; exit 3; }
}
# read_clock: now, and the end of the `full` backoff (epoch, 0 with none; a file that does not
# parse is none). full and take call it after pool_lock: a clock read before the lock can be
# older than what another orchestrator wrote while this one waited (#750 review).
read_clock() {
  local fu=""
  now=$(orch_now)
  full_until=0
  [[ ! -f "$pool/full" ]] || fu=$(sed -n 's/^until=\([0-9]\{1,12\}\)$/\1/p' "$pool/full" 2>/dev/null || true)
  [[ -z "$fu" ]] || full_until=$((10#$fu))
  # A backoff end more than an hour away is read as an hour away (a clock stepped back).
  ((full_until <= now + 3600)) || full_until=$((now + 3600))
}

if [[ "$cmd" == full ]]; then
  pool_lock
  read_clock
  until_t=$((now + 10#$for_s))
  ((full_until <= until_t)) || until_t=$full_until
  printf 'until=%d\n' "$until_t" | put "$pool/full"
  at=""; orch_iso_into at "$until_t"
  echo "full until $at"
  exit 0
fi

if [[ "$cmd" == release ]]; then
  [[ "${token%/*}" == "$pool/launch" && "${token##*/}" =~ ^tok-[0-9]+-[0-9]+-[0-9]+$ ]] ||
    usage_err "--token takes a path take printed, under $pool/launch, not: $token"
  pool_lock
  rm -f "$token"
  echo "released ${token##*/}"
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
  # A header count past max_n is refused, like --running (#750 review): exit 2 with the reason.
  counts=$(awk -F' — ' -v max="$max_n" '
    /^[0-9]+ need input/ {
      for (i = 1; i <= split($0, part, "·"); i++) {
        s = part[i]; gsub(/^[[:space:]]+|[[:space:]]+$/, "", s)
        if (s !~ /^[0-9]+ need input$/ && s !~ /^[0-9]+ running$/) continue
        v = s; sub(/ .*/, "", v)
        if (length(v) > 4 || v + 0 > max) { bad = s; exit 2 }
        head += v + 0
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
    END {
      if (bad != "") { printf "%s: a running count is a whole number up to %d, not: %s", FILENAME, max, bad; exit 2 }
      for (r in n) printf "%s\t%d\n", r, n[r]; printf "=\t%d\n", (head > listed ? head : listed)
    }' "$workers") || usage_err "$counts"
else
  counts=$(tr ',' '\n' <<<"$running" | awk -F= 'NF == 2 { r = tolower($1); n[r] += $2; t += $2 }
    END { for (r in n) printf "%s\t%d\n", r, n[r]; printf "=\t%d\n", t }')
fi
demand_lines=""
[[ ! -f "$pool/demand" ]] || demand_lines=$(cat "$pool/demand")

# pool_jq CMD EXTRA: the share, free or report answer; EXTRA is one repository per line, each
# counted as one more running worker of it (take's recent launches and held tokens).
pool_jq() {
  jq -rn --arg cmd "$1" --arg repo "$repo" --argjson cap "$cap" --argjson reserve "$reserve" \
    --argjson now "$now" --argjson full "$full_until" --arg counts "$counts" --arg extra "$2" \
    --arg demand "$demand_lines" --arg weights "$weights" "$pool_prog"
}
pool_prog='
  def lines: split("\n") | map(sub("\r$"; "")) | map(select(length > 0));
  ([$cap - $reserve, 0] | max) as $P
  | (reduce ($weights | lines[] | split(" ") | map(select(length > 0))) as $w ({}; .[$w[0] | ascii_downcase] = ($w[1] | tonumber))) as $wt
  | (reduce ($counts | lines[] | split("\t")) as $c ({}; .[$c[0]] = ($c[1] | tonumber))) as $cnt0
  | (reduce ($extra | lines[]) as $x ($cnt0; .[$x] = ((.[$x] // 0) + 1) | .["="] = ((.["="] // 0) + 1))) as $cnt
  | ($cnt["="] // 0) as $total
  | ($cnt | del(.["="])) as $run
  | ($now < $full) as $isfull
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
  | def free($r): if $isfull then 0 else [0, ([(($share[$r] // 0) - ($run[$r] // 0)), ($P - $total)] | min)] | max end;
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
        + (if $isfull then " full until \($full | todate)" else "" end)
    end'

if [[ "$cmd" != take ]]; then
  read_clock
  pool_jq "$cmd" ""
  exit 0
fi

# take: one launch token, under the lock, past the backoff, the pacer and this repository's free.
pool_lock
read_clock
# A launch or token stamped more than 300 s after now (a clock stepped back, or another host's
# skew) is clamped: it is stamped now, in the file too, so it counts and is kept but expires 60 s
# (a launch) or 300 s (a token) from now. One stamped up to 300 s after now stays live as written.
# Only an entry 60 s (a launch) or 300 s (a token) older than now is swept.
lim=$((now + 300))
recent=""
if [[ -f "$pool/launches" ]]; then
  if awk -F'\t' -v lim="$lim" 'NF == 2 && $1 ~ /^[0-9]+$/ && length($1) <= 12 && $1 + 0 > lim { f = 1 } END { exit !f }' "$pool/launches"; then
    clamped=$(awk -F'\t' -v now="$now" -v lim="$lim" 'NF == 2 && $1 ~ /^[0-9]+$/ && length($1) <= 12 && $2 ~ /^[a-z0-9._-]+\/[a-z0-9._-]+$/ { print ($1 + 0 > lim ? now : $1) "\t" $2 }' "$pool/launches")
    printf '%s\n' "$clamped" | put "$pool/launches"
  fi
  recent=$(awk -F'\t' -v now="$now" 'NF == 2 && $1 ~ /^[0-9]+$/ && length($1) <= 12 && now - $1 < 60 && $2 ~ /^[a-z0-9._-]+\/[a-z0-9._-]+$/' "$pool/launches")
fi
held="" n_launch=0
for t in "$pool/launch"/tok-*; do
  [[ -f "$t" ]] || continue
  read -r t_repo t_at _ <"$t" || true
  if [[ "$t_repo" =~ ^[a-z0-9._-]+/[a-z0-9._-]+$ && "$t_at" =~ ^[0-9]{1,12}$ ]]; then
    if ((10#$t_at > lim)); then
      t_at=$now
      printf '%s %s\n' "$t_repo" "$now" | put "$t"
    fi
  fi
  if [[ "$t_repo" =~ ^[a-z0-9._-]+/[a-z0-9._-]+$ && "$t_at" =~ ^[0-9]{1,12}$ ]] && ((now - 10#$t_at < 300)); then
    # A token still held after its launch left the 60 s window counts on its own.
    ((now - 10#$t_at < 60)) || held+="$t_repo"$'\n'
  else
    rm -f "$t"
  fi
done
[[ -z "$recent" ]] || n_launch=$(wc -l <<<"$recent")
n_launch=$((n_launch))
if ((now < full_until)); then
  at=""; orch_iso_into at "$full_until"
  echo "hive-pool.sh: Hive answered full; no launch until $at" >&2
  exit 4
fi
if ((n_launch >= 20)); then
  first=$(cut -f1 <<<"$recent" | sort -n | sed -n 1p)
  at=""; orch_iso_into at "$((first + 60))"
  echo "hive-pool.sh: $n_launch launches in the last 60 s (Hive allows 20 a minute); next at $at" >&2
  exit 5
fi
f=$(pool_jq free "$(cut -s -f2 <<<"$recent")"$'\n'"$held")
if ((f < 1)); then
  echo "hive-pool.sh: no free Hive slot for $repo" >&2
  exit 4
fi
{
  [[ -z "$recent" ]] || printf '%s\n' "$recent"
  printf '%s\t%s\n' "$now" "$repo"
} | put "$pool/launches"
tok="$pool/launch/tok-$now-$$-$RANDOM"
printf '%s %s\n' "$repo" "$now" | put "$tok"
echo "$tok"
