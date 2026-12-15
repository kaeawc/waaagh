#!/usr/bin/env bash
# External agent lanes (#433): hosted coding agents started and steered through a chat
# conversation. Each is an ordinary lanes.tsv row (lane-claim.sh), keyed ext:<session ID> with its
# work/<N>-<slug> branch, never by the conversation's title. Rules: skills/orchestrate/external-agents.md.
#
# Usage: external-lane.sh reserve --issues N[,M] --branch B [--agent NAME] [--files P[,P]]
#                                 [--cap K] [--ttl SECONDS] [--repo OWNER/REPO]
#        external-lane.sh bind    --issues N --session ID [--repo OWNER/REPO]
#        external-lane.sh release --issues N [--repo OWNER/REPO]
#        external-lane.sh list    [--repo OWNER/REPO]
#        external-lane.sh reconcile --live FILE [--apply [--force]] [--ttl SECONDS] [--repo OWNER/REPO]
#        external-lane.sh pool    --free K --live FILE [--repo OWNER/REPO]
#   reserve  before asking the agent for a session: refuses (exit 3) an issue an active lane of
#            any engine, an external session still working with no PR yet, or an open PR already
#            covers (lane-claim.sh add), and holds it back (exit 5, "wait: ... not before ISO")
#            while the agent's dispatches in the last rolling hour reach its cap (--cap, else
#            ORCHESTRATE_EXTERNAL_HOURLY_CAP; none when neither is set). On success the issue is
#            claimed by the row ext:pending-<N> (N the first issue) and the dispatch is logged.
#            The log line is written first and removed again when the claim is refused, so a
#            reserve killed mid-claim leaves a counted dispatch, never a row with no log line.
#            B must be work/<N>-<slug>. The cap check, the claim and the log line run under one
#            lock (_slots.sh slot_lock on <state dir>/external-dispatch), so parallel reserves
#            never pass the cap together; it waits ORCHESTRATE_EXTERNAL_LOCK_WAIT seconds (default
#            120) for it, then exit 4. A reservation on one of the issues that has expired (below)
#            is ended (abandoned) first, so it no longer holds the issue.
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
#            issues N" for an active lane whose session is gone, "pending: issue N reserved ISO"
#            for a reservation never bound, and "expired: issue N reserved ISO" for one older than
#            the TTL (--ttl, else ORCHESTRATE_EXTERNAL_PENDING_TTL, else 7200 seconds) or with no
#            logged dispatch at all (left by an older copy that logged after the claim; reads
#            "reserved -"). --apply ends each dead lane and each expired reservation (abandoned),
#            reading and ending under the dispatch lock, so a reserve running meanwhile is never
#            judged on its half-written state (exit 4 when the lock stays busy); a lane that ended
#            between the read and the end prints "no active lane ..." and is skipped. It needs a
#            complete live list: it is refused (exit 3, nothing changed) when FILE holds no ID,
#            or when it would end more than half of the bound lanes, unless --force (which
#            overrides only the second).
#   pool     K free candidates (issues-ranked.sh ... | wc -l) against the idle lanes: live
#            sessions in FILE with no active lane. Prints "ok: ..." or "low: ..." (exit 3) when K
#            is below the idle count: split large issues into sub-issues, do not file new feature
#            work to fill lanes.
# State: lanes.tsv (through lane-claim.sh) and external-dispatch.log (epoch<TAB>agent<TAB>issues)
# in the state dir. Reads GitHub only through lane-claim.sh (reserve).
# Exit: 0 ok | 2 usage | 3 refused (conflict, no such active lane, low pool, unsafe --apply) |
#       4 open PRs unreadable, or lanes.tsv (lane-claim.sh) or the dispatch lock held | 5 hourly cap reached
set -euo pipefail
# This script's directory with no subshell or dirname process: every script start pays for it (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"
# shellcheck source=_slots.sh
source "$here/_slots.sh"
orch_gh_priority normal

case "${1:-}" in
  -h | --help) orch_usage; exit 0 ;;
  reserve | bind | release | list | reconcile | pool) cmd=$1; shift ;;
  *) orch_usage >&2; exit 2 ;;
esac
repo="" issues="" branch="" agent="" files="" cap="${ORCHESTRATE_EXTERNAL_HOURLY_CAP:-}" session=""
live="" apply=no force=no free="" ttl="${ORCHESTRATE_EXTERNAL_PENDING_TTL:-7200}"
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
    --force) force=yes; shift ;;
    --ttl) ttl=$2; shift 2 ;;
    --free) free=$2; shift 2 ;;
    -h | --help) orch_usage; exit 0 ;;
    *) echo "external-lane.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done
bad() { echo "external-lane.sh: $1" >&2; exit 2; }
[[ "$ttl" =~ ^[1-9][0-9]*$ ]] || bad "the pending TTL must be a positive number of seconds"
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
# reserved_epoch N: when the newest dispatch for first issue N was logged (epoch), or nothing.
reserved_epoch() {
  [[ -f "$dlog" ]] || return 0
  awk -F'\t' -v n="$1" '{ split($3, a, ","); if (a[1] == n) t = $1 } END { if (t != "") print t }' "$dlog"
}
# reserved_at N: the same as ISO, or "-".
reserved_at() {
  local t
  t=$(reserved_epoch "$1")
  if [[ -n "$t" ]]; then orch_iso "$t"; else echo "-"; fi
}
# expired N: the reservation for first issue N is older than the TTL, or has no logged dispatch.
# reserve logs before it claims, so a row with no log line is no reserve in flight: an older copy
# killed between its claim and its log line left it, and it has no time to count from.
expired() {
  local t
  t=$(reserved_epoch "$1")
  [[ -z "$t" ]] || (($(orch_now) - t > ttl))
}
# unlog LINE: remove LINE, the last line of the dispatch log, written by this reserve (under the lock).
unlog() {
  local tmp="$dlog.tmp.$$"
  awk -v l="$1" 'NR > 1 { print p } { p = $0 } END { if (NR && p != l) print p }' "$dlog" >"$tmp"
  if [[ -s "$tmp" ]]; then mv -f "$tmp" "$dlog"; else rm -f "$tmp" "$dlog"; fi
}
# dispatch_lock: hold the dispatch lock (fd 8) until this run exits; exit 4 after the wait.
dispatch_lock() {
  local d="$state/external-dispatch" wait=${ORCHESTRATE_EXTERNAL_LOCK_WAIT:-120}
  [[ "$wait" =~ ^[0-9]+$ ]] || bad "ORCHESTRATE_EXTERNAL_LOCK_WAIT must be whole seconds"
  mkdir -p "$d"
  local end=$((SECONDS + wait))
  until slot_lock "$d"; do
    if ((SECONDS >= end)); then
      echo "external-lane.sh: the dispatch lock ($d) is held; try again" >&2
      exit 4
    fi
    sleep 0.1
  done
  trap 'slot_unlock "$state/external-dispatch"' EXIT
}

case "$cmd" in
  reserve)
    agent=${agent:-external}
    dispatch_lock
    now=$(orch_now)
    if [[ -n "$cap" && -f "$dlog" ]]; then
      read -r used oldest < <(awk -F'\t' -v a="$agent" -v since=$((now - 3600)) '
        $2 == a && $1 > since { n++; if (!o || $1 < o) o = $1 } END { print n + 0, o + 0 }' "$dlog")
      if ((used >= cap)); then
        echo "wait: $agent had $used dispatches in the last hour (cap $cap); not before $(orch_iso $((oldest + 3600)))"
        exit 5
      fi
    fi
    # An expired reservation on one of these issues no longer holds it: end it first.
    while IFS=$'\t' read -r key br iss ag; do
      [[ "$key" == ext:pending-* ]] || continue
      hit=no
      for i in ${iss//,/ }; do
        if [[ ",$issues," == *",$i,"* ]]; then hit=yes; fi
      done
      if [[ "$hit" == yes ]] && expired "${iss%%,*}"; then
        echo "expired: issue ${iss%%,*} reserved $(reserved_at "${iss%%,*}"); ending $key" >&2
        claim set --worktree "$key" --status abandoned >/dev/null 8>&- || true
      fi
    done < <(ext_rows)
    # Log first: a reserve killed during the claim (its lane-claim.sh may still finish) leaves a
    # dispatch the cap counts and the TTL ages, never a pending row with no log line (#738).
    line="$now"$'\t'"$agent"$'\t'"$issues" rc=0
    printf '%s\n' "$line" >>"$dlog"
    claim add --worktree "ext:pending-$first" --branch "$branch" --issues "$issues" \
      ${files:+--files "$files"} --agent "external:$agent" 8>&- || rc=$?
    if ((rc != 0)); then
      unlog "$line"
      exit "$rc"
    fi ;;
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
    # --apply reads and ends under the dispatch lock: a reserve between ending an expired row and
    # claiming the issue again must not have its fresh row ended as the old one (#738).
    if [[ "$apply" == yes ]]; then dispatch_lock; fi
    ids=$(live_ids) rows=$(ext_rows) rc=0 ends="" bound=0 dead=0
    while IFS= read -r id; do
      [[ -n "$id" ]] || continue
      awk -F'\t' -v k="ext:$id" '$1 == k { f = 1 } END { exit !f }' <<<"$rows" || echo "unknown: $id"
    done <<<"$ids"
    while IFS=$'\t' read -r key br iss ag; do
      [[ -n "$key" ]] || continue
      if [[ "$key" == ext:pending-* ]]; then
        if expired "${iss%%,*}"; then
          echo "expired: issue ${iss%%,*} reserved $(reserved_at "${iss%%,*}")"
          ends+="$key "
        else
          echo "pending: issue ${iss%%,*} reserved $(reserved_at "${iss%%,*}")"
        fi
        continue
      fi
      bound=$((bound + 1))
      if ! grep -qxF -- "${key#ext:}" <<<"$ids"; then
        echo "dead: ${key#ext:} issues $iss"
        ends+="$key " dead=$((dead + 1))
      fi
    done <<<"$rows"
    [[ "$apply" == yes && -n "$ends" ]] || exit 0
    # --apply trusts the live list: an empty or partial one would end lanes still working.
    if [[ -z "$ids" ]] && ((dead > 0)); then
      echo "refused: $live lists no live session; --apply needs the complete list (nothing ended)"
      exit 3
    fi
    if ((dead * 2 > bound)) && [[ "$force" != yes ]]; then
      echo "refused: --apply would end $dead of $bound bound lanes; check the live list is complete, or add --force (nothing ended)"
      exit 3
    fi
    for key in $ends; do
      r=0 out=$(exec 8>&-; claim set --worktree "$key" --status abandoned) || r=$?
      # Ended since the read (released, bound, set by hand): nothing left to end.
      if ((r == 3)); then
        echo "$out (ended since reconcile read it; skipped)"
      elif ((r != 0)); then
        rc=$r
      fi
    done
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
