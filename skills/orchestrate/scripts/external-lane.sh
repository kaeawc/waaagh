#!/usr/bin/env bash
# External agent lanes (#433): hosted coding agents started and steered through a chat
# conversation. Each is an ordinary lanes.tsv row (lane-claim.sh), keyed ext:<session ID> with its
# work/<N>-<slug> branch, never by the conversation's title. Rules: skills/orchestrate/external-agents.md.
#
# Usage: external-lane.sh reserve --issues N[,M] --branch B [--agent NAME] [--files P[,P]]
#                                 [--cap K] [--repo OWNER/REPO]
#        external-lane.sh bind    --issues N --session ID [--repo OWNER/REPO]
#        external-lane.sh release --issues N [--repo OWNER/REPO]
#        external-lane.sh list    [--repo OWNER/REPO]
#        external-lane.sh reconcile --live FILE [--apply] [--repo OWNER/REPO]
#        external-lane.sh pool    --free K --live FILE [--repo OWNER/REPO]
#   reserve  before asking the agent for a session: refuses (exit 3) an issue an active lane of
#            any engine, an external session still working with no PR yet, or an open PR already
#            covers (lane-claim.sh add), and holds it back (exit 5, "wait: ... not before ISO")
#            while the agent's dispatches in the last rolling hour reach its cap (--cap, else
#            ORCHESTRATE_EXTERNAL_HOURLY_CAP; none when neither is set). On success the issue is
#            claimed by the row ext:pending-<N> (N the first issue) and the dispatch is logged.
#            B must be work/<N>-<slug>.
#   bind     once the agent confirms the session: the pending row takes the key ext:<ID>
#            (lane-claim.sh rekey), so the issue is never unclaimed in between. Refused when ID
#            already holds an active lane (one task per conversation).
#   release  the dispatch was dropped or refused (no session came back): the pending row ends
#            (abandoned). The dispatch still counts against the hourly cap.
#   list     the active external lanes: "lane ext:ID branch B issues N agent A"; a reserved lane
#            with no session yet reads "pending ... reserved <ISO>".
#   reconcile  FILE holds the live session IDs the chat system shows (one per line, # comments),
#            found by membership and the lane naming convention. Prints "unknown: ID" for a live
#            session with no active lane (record it with reserve + bind, or retire it), "dead: ID
#            issues N" for an active lane whose session is gone, and "pending: issue N reserved
#            ISO" for a reservation never bound. --apply ends each dead lane (abandoned).
#   pool     K free candidates (issues-ranked.sh ... | wc -l) against the idle lanes: live
#            sessions in FILE with no active lane. Prints "ok: ..." or "low: ..." (exit 3) when K
#            is below the idle count: split large issues into sub-issues, do not file new feature
#            work to fill lanes.
# State: lanes.tsv (through lane-claim.sh) and external-dispatch.log (epoch<TAB>agent<TAB>issues)
# in the state dir. Reads GitHub only through lane-claim.sh (reserve).
# Exit: 0 ok | 2 usage | 3 refused (conflict, no such lane, low pool) | 4 open PRs unreadable or
#       lanes.tsv locked (lane-claim.sh) | 5 hourly cap reached
set -euo pipefail
# This script's directory with no subshell or dirname process: every script start pays for it (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"
orch_gh_priority normal

case "${1:-}" in
  -h | --help) orch_usage; exit 0 ;;
  reserve | bind | release | list | reconcile | pool) cmd=$1; shift ;;
  *) orch_usage >&2; exit 2 ;;
esac
repo="" issues="" branch="" agent="" files="" cap="${ORCHESTRATE_EXTERNAL_HOURLY_CAP:-}" session=""
live="" apply=no free=""
while (($#)); do
  case "$1" in
    --repo) repo=$2; shift 2 ;;
    --issues) issues=$2; shift 2 ;;
    --branch) branch=$2; shift 2 ;;
    --agent) agent=$2; shift 2 ;;
    --files) files=$2; shift 2 ;;
    --cap) cap=$2; shift 2 ;;
    --session) session=$2; shift 2 ;;
    --live) live=$2; shift 2 ;;
    --apply) apply=yes; shift ;;
    --free) free=$2; shift 2 ;;
    -h | --help) orch_usage; exit 0 ;;
    *) echo "external-lane.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done
bad() { echo "external-lane.sh: $1" >&2; exit 2; }
first=${issues%%,*}
case "$cmd" in
  reserve)
    [[ "$issues" =~ ^[0-9]+(,[0-9]+)*$ ]] || bad "--issues N[,M] is required"
    [[ "$branch" == "work/$first-"?* && "$branch" != *[[:space:]]* ]] || bad "--branch must be work/$first-<slug>"
    [[ -z "$cap" || "$cap" =~ ^[1-9][0-9]*$ ]] || bad "the hourly cap must be a positive number"
    [[ "$agent$files" != *[[:space:]]* ]] || bad "--agent and --files take no spaces" ;;
  bind)
    [[ "$issues" =~ ^[0-9]+$ ]] || bad "--issues N is required (the first issue of the reservation)"
    [[ -n "$session" && "$session" =~ ^[A-Za-z0-9._:-]+$ ]] || bad "--session ID is required (letters, digits, . _ : -)" ;;
  release) [[ "$issues" =~ ^[0-9]+$ ]] || bad "--issues N is required (the first issue of the reservation)" ;;
  reconcile) [[ -n "$live" ]] || bad "--live FILE is required" ;;
  pool) [[ "$free" =~ ^[0-9]+$ && -n "$live" ]] || bad "--free K and --live FILE are required" ;;
esac
if [[ -n "$live" && ! -r "$live" ]]; then bad "cannot read $live"; fi
repo=$(orch_repo "$repo")
state=$(orch_state_dir "$repo")
lanes="$state/lanes.tsv" dlog="$state/external-dispatch.log"
claim() { "$here/lane-claim.sh" "$@" --repo "$repo"; }

# ext_rows: active external lanes as key<TAB>branch<TAB>issues<TAB>agent.
ext_rows() {
  [[ -f "$lanes" ]] || return 0
  awk -F'\t' -v OFS='\t' '!/^#/ && NF >= 6 && $1 ~ /^ext:/ && $NF !~ /^(done|merged|closed|abandoned)$/ { print $1, $2, $3, $5 }' "$lanes"
}
# live_ids: the session IDs in --live, one per line.
live_ids() { sed 's/#.*//; s/^[[:space:]]*//; s/[[:space:]]*$//' "$live" | awk 'NF && !seen[$0]++'; }
# reserved_at N: when the newest dispatch for first issue N was logged (ISO), or "-".
reserved_at() {
  local t=""
  if [[ -f "$dlog" ]]; then
    t=$(awk -F'\t' -v n="$1" '{ split($3, a, ","); if (a[1] == n) t = $1 } END { print t }' "$dlog")
  fi
  if [[ -n "$t" ]]; then orch_iso "$t"; else echo "-"; fi
}

case "$cmd" in
  reserve)
    agent=${agent:-external} now=$(orch_now)
    if [[ -n "$cap" && -f "$dlog" ]]; then
      read -r used oldest < <(awk -F'\t' -v a="$agent" -v since=$((now - 3600)) '
        $2 == a && $1 > since { n++; if (!o || $1 < o) o = $1 } END { print n + 0, o + 0 }' "$dlog")
      if ((used >= cap)); then
        echo "wait: $agent had $used dispatches in the last hour (cap $cap); not before $(orch_iso $((oldest + 3600)))"
        exit 5
      fi
    fi
    rc=0
    claim add --worktree "ext:pending-$first" --branch "$branch" --issues "$issues" \
      ${files:+--files "$files"} --agent "external:$agent" || rc=$?
    ((rc == 0)) || exit "$rc"
    printf '%s\t%s\t%s\n' "$now" "$agent" "$issues" >>"$dlog" ;;
  bind)
    if ext_rows | awk -F'\t' -v k="ext:$session" '$1 == k { f = 1 } END { exit !f }'; then
      echo "refused: session $session already holds an active lane (one task per conversation)"; exit 3
    fi
    claim rekey --worktree "ext:pending-$issues" --to "ext:$session" ;;
  release) claim set --worktree "ext:pending-$issues" --status abandoned ;;
  list)
    while IFS=$'\t' read -r key br iss ag; do
      if [[ "$key" == ext:pending-* ]]; then
        echo "pending $key branch $br issues $iss agent $ag reserved $(reserved_at "${iss%%,*}")"
      else
        echo "lane $key branch $br issues $iss agent $ag"
      fi
    done < <(ext_rows) ;;
  reconcile)
    ids=$(live_ids) rows=$(ext_rows) rc=0
    while IFS= read -r id; do
      [[ -n "$id" ]] || continue
      awk -F'\t' -v k="ext:$id" '$1 == k { f = 1 } END { exit !f }' <<<"$rows" || echo "unknown: $id"
    done <<<"$ids"
    while IFS=$'\t' read -r key br iss ag; do
      [[ -n "$key" ]] || continue
      if [[ "$key" == ext:pending-* ]]; then
        echo "pending: issue ${iss%%,*} reserved $(reserved_at "${iss%%,*}")"
      elif ! grep -qxF -- "${key#ext:}" <<<"$ids"; then
        echo "dead: ${key#ext:} issues $iss"
        if [[ "$apply" == yes ]]; then claim set --worktree "$key" --status abandoned >/dev/null || rc=$?; fi
      fi
    done <<<"$rows"
    exit "$rc" ;;
  pool)
    rows=$(ext_rows) idle=0
    while IFS= read -r id; do
      [[ -n "$id" ]] || continue
      awk -F'\t' -v k="ext:$id" '$1 == k { f = 1 } END { exit !f }' <<<"$rows" || idle=$((idle + 1))
    done < <(live_ids)
    if ((free < idle)); then
      echo "low: $free free candidates for $idle idle lanes; split large issues into sub-issues, do not file new feature work"
      exit 3
    fi
    echo "ok: $free free candidates for $idle idle lanes" ;;
esac
