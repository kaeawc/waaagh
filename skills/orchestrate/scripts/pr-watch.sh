#!/usr/bin/env bash
# Event-driven PR watch for a local orchestrator (#636): follows a set of open PRs with
# `gh event listen --follow` (gh 2.106+), one stream per PR, and prints one line per meaningful
# change, so the host's Monitor wakes the orchestrator within seconds of a PR's CI finishing,
# without a polling tick. Arm one watch per session, under the host's Monitor; keep the timed tick
# only as a long heartbeat (30 min or more).
#
# Usage: pr-watch.sh watch --repo OWNER/REPO (--prs N[,M...] | --mine) [--cap N] [--poll SECONDS]
#                    [--polls N]
#        pr-watch.sh mode [--repo OWNER/REPO]...
#   watch  one line per change on stdout: `<repo>#<n> <kind> [detail]`, kind one of
#            checks-done pass|fail:<checks>   every check run on the head completed
#            merged | closed                  the PR left the open state (its stream ends)
#            review count=<n>                 a review was submitted
#            conflict                         GitHub reports the PR's merge state dirty
#            pushed head=<sha7>               the head changed
#          Each stream is `gh event listen --resource <PR URL> --follow --event <the five PR
#          types> --timeout 24h` (a subscription's lifetime, so a watch killed with no cleanup
#          leaves no gh behind for longer), its events tagged by --jq and its stderr merged in.
#          Each event only wakes the watch: it re-reads the PR (pulls/<n>, the head's check runs
#          and commit statuses, the review count) and prints what differs from the last reading,
#          so an event GitHub repeats, or one that changes nothing above, prints nothing. Every
#          status line gh prints (it prints one each time the stream attaches or reattaches, and
#          events are not replayed across a reconnect) re-reads it the same way. The reading
#          before the stream starts is the baseline and prints nothing.
#          Falls back to the bounded `pr-ready.sh --repo R --delta` poll (every --poll seconds,
#          default 600, at most --polls passes, default 6; each changed row printed as
#          `<repo>#<n> poll <VERDICT> <detail>`) and says so on stderr with
#          `pr-watch: fallback=poll reason=<reason> ...` where reason is no-gh-event (no `gh event
#          listen`, or a gh that refuses its flags: said once), cap (more PRs open than --cap,
#          default 8; accounts have a limited number of subscriptions), auth (gh exit 4),
#          timeout (gh exit 8, the 24 h bound) or stream-dropped (the stream ended while the PR
#          is still open). A stream's line carries `pr=<n> exit=<gh's status>` and gh's own
#          last stderr line (`stderr=...`). Other streams keep running.
#          --mine: the open PRs authored by ORCHESTRATE_AUTHOR (else the gh user).
#          While it runs, <state dir>/pr-watch.armed holds `pid= host= since= mode=events|poll
#          prs= [reason=]`; it is removed on exit.
#   mode   for each --repo, else each repository with a state dir: one line
#            mode <repo> traveling since=<iso>        the host's TRAVELING marker (travel.sh enter:
#                                                     ci-tick, broker and webhook routine drive it)
#            mode <repo> local-event prs=<list>       a live pr-watch.sh on event streams
#            mode <repo> polling [pr-watch=<state>]   no live watch, or one in fallback=poll
#          `modes none` when no repository has a state dir.
# Env: PR_WATCH_FAKE_SLEEP=1 (tests: waits logged as "pr-watch: wait <s>"), ORCHESTRATE_STATE_DIR,
#   ORCHESTRATE_AUTHOR, ORCHESTRATE_NOW
# Exit: 0 every watched PR left the open state, the poll bound was reached, or mode printed |
#       2 usage | 3 another live pr-watch.sh already watches the repo on this host (one watch per
#       session) | 4 --mine could not read the gh user or the open PRs
set -euo pipefail
# This script's directory with no subshell or dirname process: every script start pays for it (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"
orch_gh_priority normal

cmd=${1:-}
case "$cmd" in -h | --help) orch_usage; exit 0 ;; esac
[[ -z "$cmd" ]] || shift
repos=() prs="" mine=no cap=8 poll=600 polls=6
bad() { echo "pr-watch.sh: $1" >&2; exit 2; }
while (($#)); do
  case "$1" in
    --repo) [[ -n "${2:-}" ]] || bad "--repo needs OWNER/REPO"; repos+=("$2"); shift 2 ;;
    --prs) prs=${2:-}; shift 2 || bad "--prs needs N[,M...]" ;;
    --mine) mine=yes; shift ;;
    --cap) cap=${2:-}; shift 2 || bad "--cap needs a number" ;;
    --poll) poll=${2:-}; shift 2 || bad "--poll needs seconds" ;;
    --polls) polls=${2:-}; shift 2 || bad "--polls needs a number" ;;
    -h | --help) orch_usage; exit 0 ;;
    *) bad "unknown argument: $1" ;;
  esac
done
for v in "cap:$cap" "poll:$poll" "polls:$polls"; do
  [[ "${v#*:}" =~ ^[1-9][0-9]*$ ]] || bad "--${v%%:*} is a positive number"
done
host=${HOSTNAME:-$(uname -n)}

# --- mode -------------------------------------------------------------------------------------
# armed_state FILE: "events <prs>" / "poll <reason>" for a live watch, "dead" for one whose PID is
# gone on this host, empty when FILE is absent.
armed_state() {
  local f=$1 kv kvs=() pid="" h="" mode="" p="" reason=""
  [[ -f "$f" ]] || return 0
  read -r -a kvs <"$f" || true
  for kv in ${kvs[@]+"${kvs[@]}"}; do
    case "$kv" in pid=*) pid=${kv#*=} ;; host=*) h=${kv#*=} ;; mode=*) mode=${kv#*=} ;; prs=*) p=${kv#*=} ;; reason=*) reason=${kv#*=} ;; esac
  done
  if [[ "$h" == "$host" && -n "$pid" ]] && ! kill -0 "$pid" 2>/dev/null; then echo dead; return; fi
  if [[ "$mode" == events ]]; then echo "events $p"; else echo "poll ${reason:-unknown}"; fi
}
if [[ "$cmd" == mode ]]; then
  [[ -z "$prs" && "$mine" == no ]] || bad "mode takes only --repo"
  root=$(orch_state_root)
  if ((${#repos[@]} == 0)) && [[ -d "$root" ]]; then
    for d in "$root"/*__*; do
      [[ -d "$d" ]] || continue
      b=${d##*/}
      repos+=("${b%%__*}/${b#*__}")
    done
  fi
  ((${#repos[@]})) || { echo "modes none"; exit 0; }
  for r in "${repos[@]}"; do
    sd="$root/${r//\//__}"
    if [[ -f "$sd/TRAVELING" ]]; then
      echo "mode $r traveling since=$(head -n 1 "$sd/TRAVELING")"
      continue
    fi
    s=$(armed_state "$sd/pr-watch.armed")
    case "$s" in
      events\ *) echo "mode $r local-event prs=${s#events }" ;;
      poll\ *) echo "mode $r polling pr-watch=fallback:${s#poll }" ;;
      dead) echo "mode $r polling pr-watch=dead" ;;
      *) echo "mode $r polling" ;;
    esac
  done
  exit 0
fi

# --- watch ------------------------------------------------------------------------------------
[[ "$cmd" == watch ]] || { orch_usage >&2; exit 2; }
((${#repos[@]} == 1)) || bad "watch needs exactly one --repo"
repo=${repos[0]}
[[ "$repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || bad "--repo is OWNER/REPO: $repo"
if [[ "$mine" == yes ]]; then
  [[ -z "$prs" ]] || bad "--prs and --mine are exclusive"
else
  [[ "$prs" =~ ^[1-9][0-9]*(,[1-9][0-9]*)*$ ]] || bad "watch needs --prs N[,M...] or --mine"
fi

orch_state_dir_into sd "$repo"
armed="$sd/pr-watch.armed"
prior=$(armed_state "$armed")
if [[ -n "$prior" && "$prior" != dead ]]; then
  echo "pr-watch: already armed for $repo: $(cat "$armed")" >&2
  exit 3
fi
work=$(mktemp -d)
streams=()
cleanup() {
  local p
  for p in ${streams[@]+"${streams[@]}"}; do kill "$p" 2>/dev/null || true; done
  [[ ! -f "$armed" ]] || ! grep -q "^pid=$$ " "$armed" || rm -f "$armed"
  rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 143' TERM INT

if [[ "$mine" == yes ]]; then
  author=$(orch_author) || { echo "pr-watch: cannot read the gh user" >&2; exit 4; }
  list=$(gh api "repos/$repo/pulls?state=open&per_page=100") || { echo "pr-watch: cannot list $repo's open PRs" >&2; exit 4; }
  prs=$(jq -r --arg a "$author" '[.[] | select(.user.login == $a) | .number] | map(tostring) | join(",")' <<<"$list")
fi
IFS=, read -r -a nums <<<"$prs"

since=$(orch_now)
arm() { # MODE [REASON]
  printf 'pid=%s host=%s since=%s mode=%s prs=%s%s\n' "$$" "$host" "$since" "$1" "${prs:--}" "${2:+ reason=$2}" >"$armed.$$"
  mv "$armed.$$" "$armed"
}

nap() {
  if [[ "${PR_WATCH_FAKE_SLEEP:-0}" == 1 ]]; then echo "pr-watch: wait $1" >&2; else sleep "$1"; fi
}

# poll_loop REASON: the bounded pr-ready.sh --delta fallback. Runs once per watch, whichever
# caller gets there first.
poll_loop() {
  mkdir "$work/polling" 2>/dev/null || return 0
  arm poll "$1"
  local i out num verdict detail
  for ((i = 1; i <= polls; i++)); do
    if out=$(orch_run pr-ready.sh --repo "$repo" --delta 2>/dev/null); then
      while IFS=$'\t' read -r num verdict _ _ _ detail; do
        [[ "$num" =~ ^[0-9]+$ ]] || continue
        echo "$repo#$num poll $verdict${detail:+ $detail}"
      done <<<"$out"
    else
      echo "pr-watch: poll $i/$polls: pr-ready.sh failed" >&2
    fi
    ((i == polls)) || nap "$poll"
  done
  echo "pr-watch: fallback=poll bound reached ($polls passes); re-arm the watch" >&2
}

if ((${#nums[@]} == 0)); then
  echo "pr-watch: no open PR to watch in $repo" >&2
  exit 0
fi
if ! gh event listen --help >/dev/null 2>&1; then
  echo "pr-watch: fallback=poll reason=no-gh-event (gh event listen needs gh 2.106+)" >&2
  poll_loop no-gh-event
  exit 0
fi
if ((${#nums[@]} > cap)); then
  echo "pr-watch: fallback=poll reason=cap (${#nums[@]} PRs > --cap $cap)" >&2
  poll_loop cap
  exit 0
fi

# pr_state N: one line "state head mergeable checks reviews": state open|closed|merged; checks
# none|pending|pass|fail:<names> (for an open PR, else -); reviews the count submitted.
pr_state() {
  local n=$1 pr st head ms checks="-" reviews runs sts
  pr=$(gh api "repos/$repo/pulls/$n") || return 1
  read -r st head ms < <(jq -r '"\(if .merged then "merged" else .state end) \(.head.sha) \(.mergeable_state // "unknown")"' <<<"$pr") || return 1
  if [[ "$st" == open ]]; then
    # Check runs and commit statuses (CI that reports through the status API), first 100 each.
    runs=$(gh api "repos/$repo/commits/$head/check-runs?per_page=100") || return 1
    sts=$(gh api "repos/$repo/commits/$head/status?per_page=100") || return 1
    checks=$(printf '%s\n%s\n' "$runs" "$sts" | jq -rs '
      [.[0].check_runs[] | {name, done: (.status == "completed"), bad: (.conclusion as $c | ["failure", "timed_out", "cancelled", "action_required", "startup_failure"] | index($c) != null)}]
      + [.[1].statuses[] | {name: .context, done: (.state != "pending"), bad: (.state == "failure" or .state == "error")}]
      | . as $r
      | if ($r | length) == 0 then "none"
        elif any($r[]; .done | not) then "pending"
        else ([$r[] | select(.bad) | .name | gsub("[[:space:],]"; "_")] | unique) as $f
          | if ($f | length) > 0 then "fail:" + ($f | join(",")) else "pass" end
        end') || return 1
  fi
  reviews=$(gh api "repos/$repo/pulls/$n/reviews?per_page=100" | jq -r 'length') || return 1
  echo "$st $head $ms $checks $reviews"
}

# report N OLD NEW: the meaningful changes from reading OLD to reading NEW, one line each.
report() {
  local tag="$repo#$1" os oh om oc orv ns nh nm nc nr
  [[ -n "$2" && "$2" != "$3" ]] || return 0
  read -r os oh om oc orv <<<"$2"
  read -r ns nh nm nc nr <<<"$3"
  case "$ns" in
    merged | closed) [[ "$os" == "$ns" ]] || echo "$tag $ns"; return 0 ;;
  esac
  [[ "$nh" == "$oh" ]] || echo "$tag pushed head=${nh:0:7}"
  case "$nc" in
    pass | fail:*) [[ "$nc" == "$oc" && "$nh" == "$oh" ]] || echo "$tag checks-done $nc" ;;
  esac
  [[ "$nm" != dirty || "$om" == dirty ]] || echo "$tag conflict"
  ((nr <= orv)) || echo "$tag review count=$nr"
}

# The event types the watch needs; `gh event listen --help` lists them.
events=com.github.pull_request.check_suite.status.changed.v1,com.github.pull_request.state.changed.v1,com.github.pull_request.review.submitted.v1,com.github.pull_request.head.changed.v1,com.github.pull_request.merge_conflict.v1
# --jq tags each event so gh's status and error lines, merged into the same pipe, are told apart.
evtag="pr-watch-event"
# follow N: one event stream. Each event line, and each status line gh prints (the attach message,
# first and after every reconnect), re-reads the PR. Ends when the PR leaves the open state; a
# stream that ends while it is open starts the poll fallback, with gh's exit status and message.
follow() {
  local n=$1 last now line ev="" msg="" bad="" gp rc=0 reason fifo="$work/stream-$1"
  last=$(pr_state "$n") || last=""
  case "${last%% *}" in merged | closed) echo "$repo#$n ${last%% *}"; return 0 ;; esac
  mkfifo "$fifo"
  gh event listen --resource "https://github.com/$repo/pull/$n" --follow --event "$events" \
    --timeout 24h --jq "\"$evtag \" + (.type // \"-\")" >"$fifo" 2>&1 &
  gp=$!
  # Stopped by the watch's cleanup: take the stream down too.
  trap 'kill "$gp" 2>/dev/null; exit 143' TERM
  while IFS= read -r line; do
    case "$line" in
      "$evtag "*) ev=${line#"$evtag "} ;;
      "") continue ;;
      *)
        # A gh that refuses the flags prints its usage after the error: keep the error, read no more.
        [[ -z "$bad" ]] || continue
        msg=$line
        case "$line" in "unknown flag"* | "unknown shorthand flag"* | "unknown command"*) bad=yes; continue ;; esac
        ;;
    esac
    now=$(pr_state "$n") || continue
    report "$n" "$last" "$now"
    last=$now
    case "${now%% *}" in merged | closed) break ;; esac
  done <"$fifo"
  case "${last%% *}" in merged | closed) kill "$gp" 2>/dev/null || true; wait "$gp" 2>/dev/null || true; return 0 ;; esac
  wait "$gp" 2>/dev/null || rc=$?
  if [[ -z "$bad" ]] && now=$(pr_state "$n"); then report "$n" "$last" "$now"; last=$now; fi
  case "${last%% *}" in merged | closed) return 0 ;; esac
  case "$bad:$rc" in
    yes:*) reason=no-gh-event ;;
    *:4) reason=auth ;;
    *:8) reason="timeout" ;;
    *) reason=stream-dropped ;;
  esac
  # A gh without these flags fails every stream the same way: say it once.
  if [[ "$reason" != no-gh-event ]] || mkdir "$work/said-no-gh-event" 2>/dev/null; then
    echo "pr-watch: fallback=poll reason=$reason pr=$n exit=$rc${msg:+ stderr=${msg:0:120}}${ev:+ last-event=${ev:0:80}}" >&2
  fi
  poll_loop "$reason"
}

arm events
for n in "${nums[@]}"; do
  follow "$n" &
  streams+=("$!")
done
for p in "${streams[@]}"; do wait "$p" || true; done
streams=()
