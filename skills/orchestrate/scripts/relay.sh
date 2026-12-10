#!/usr/bin/env bash
# Relay ledger: every message the orchestrator sends a peer session, tracked as queued -> delivered
# -> acked -> done, so "sent" is never reported as "done". Doctrine: session-topology.md.
#
# Usage: relay.sh <command> [--repo OWNER/REPO] [options]
#   send --to PEER --text PLAN [--owner-quote WORDS] [--date YYYY-MM-DD] [--ref N]
#             record a new message (state queued), print its id on the first line and then the
#             body to pass to the messaging tool: the owner's words verbatim as a dated quote (when
#             given), the plan, and the reply contract "ACK <id>" / "DONE <id> <evidence>".
#   send --hive SESSION --intent steer|queue [--state WORKER_STATE] --text PLAN [send options]
#             the same to a Hive worker (peer hive:SESSION): prints the id, then one line
#             "hive_message_session {to, text, intent}" for the orchestrator to call; relay.sh
#             never calls Hive. queue with --state idle or completed is refused (exit 3): that
#             worker takes no other turn, so it never reads a queued message.
#   resend --id ID   the resend-once rule for a queued Hive message past its window: prints the
#             call again with a "same as before; ignore duplicates" note and restarts the window;
#             a second resend is refused (exit 3): tell the owner the worker may be stuck.
#   hive-ack --session S --follow FILE [--after N]
#             read a saved hive_follow or hive_get_session_messages answer (JSON; common key
#             spellings accepted). Only a worker message (role assistant, agent or worker) moves
#             a message: naming its id -> delivered, "ACK <id>" -> acked, "DONE <id> <evidence>"
#             -> done; the message showing in the transcript is not proof. Prints "duplicate ..."
#             once per unconfirmed-... id, and "cursor-jump ..." (exit 6) when the answer's after
#             passes messages it did not show (or --after, the cursor sent, when it showed none).
#   hive-guard resume --state S         exit 0 only when S is completed or expired; else 3
#             (hive_resume_session answers HTTP 400 on any other run)
#   hive-guard launch --conflict FILE   a saved hive_launch_session answer: on a 409
#             "Idempotency-Key was already used", exit 3 and say to list the workers before a new
#             attempt number; else 0
#   mark --id ID --state delivered|acked|done|failed [--evidence E] [--note N]
#             move a message forward. delivered: the peer started a turn that includes it (seen in
#             its events or reply); acked: the peer said it took it on; done: needs --evidence (a
#             PR, comment or commit URL, or a file:line); failed: it expired, was refused or the
#             peer ended without it. States only move forward.
#   reply --from PEER --text REPLY
#             read a peer's reply and apply every "ACK <id>" and "DONE <id> <evidence>" line in it
#             for messages sent to PEER; prints one "<id> <state>" line per change
#   say --id ID       one line for the owner, in exact words ("queued to triage, no receipt yet")
#   status [--open] [--to PEER]
#             id, peer, state, age in minutes, ref, summary per message (--open: not done/failed)
#   check [--ack-within MIN] [--done-within MIN]
#             open messages past their window: "overdue-ack" (queued or delivered longer than
#             --ack-within, default 30) or "overdue-done" (acked longer than --done-within, default
#             240), one line each. A queued Hive message is timed from its last send and ends in
#             a 7th field: "resend-once: ..." or, once resent, "resent-once: tell the owner ..."
# State: <state dir>/relay.tsv (id, peer, state, sent_at, updated_at, ref, summary, evidence,
#        and for Hive: intent, resends), <state dir>/relay/<id>.txt (the body as sent),
#        <state dir>/relay.log (every transition), <state dir>/relay-hive-dups.tsv (duplicates seen).
# Exit: 0 ok | 2 usage | 3 refused (unknown id, backward move, done without evidence, a reply
#       naming an id sent to another peer, a queue to an idle worker, a second resend, a guard)
#       | 4 check found overdue messages | 5 reply had no ACK/DONE line for an open message of
#       that peer | 6 hive-ack found a cursor jump
set -euo pipefail
# This script's directory with no subshell or dirname process: every script start pays for it (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"
orch_gh_priority normal

usage() { orch_usage >&2; exit 2; }
cmd=${1:-}
case "$cmd" in
  send | mark | reply | say | status | check | resend | hive-ack) shift ;;
  hive-guard) guard=${2:-}; shift $(($# > 1 ? 2 : 1)) ;;
  -h | --help) orch_usage; exit 0 ;;
  *) usage ;;
esac
repo="" to="" text="" quote="" date="" ref="" id="" new="" evidence="" note="" from="" open=no
hive="" intent="" session="" follow="" after="" conflict=""
ack_within=30 done_within=240
while (($#)); do
  case "$1" in
    --repo) repo=$2; shift 2 ;;
    --to) to=$2; shift 2 ;;
    --hive) hive=$2; shift 2 ;;
    --intent) intent=$2; shift 2 ;;
    --session) session=$2; shift 2 ;;
    --follow) follow=$2; shift 2 ;;
    --after) after=$2; shift 2 ;;
    --conflict) conflict=$2; shift 2 ;;
    --from) from=$2; shift 2 ;;
    --text) text=$2; shift 2 ;;
    --owner-quote) quote=$2; shift 2 ;;
    --date) date=$2; shift 2 ;;
    --ref) ref=${2#\#}; shift 2 ;;
    --id) id=$2; shift 2 ;;
    --state) new=$2; shift 2 ;;
    --evidence) evidence=$2; shift 2 ;;
    --note) note=$2; shift 2 ;;
    --open) open=yes; shift ;;
    --ack-within) ack_within=$2; shift 2 ;;
    --done-within) done_within=$2; shift 2 ;;
    -h | --help) orch_usage; exit 0 ;;
    *) echo "relay.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done
peer_ok() { [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._:-]*$ ]]; }
case "$cmd" in
  send) [[ -n "$text" && -z "$hive$intent$new" ]] || [[ -n "$text" && -z "$to" ]] || usage
    if [[ -n "$hive" ]]; then peer_ok "$hive" && [[ "$intent" == steer || "$intent" == queue ]] || usage; to="hive:$hive"; fi
    peer_ok "$to" && [[ -z "$new" || "$new" =~ ^[a-z_-]+$ ]] || usage
    [[ -z "$date" || "$date" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || usage
    [[ -z "$ref" || "$ref" =~ ^[0-9]+$ ]] || usage ;;
  mark) [[ -n "$id" ]] || usage
    case "$new" in delivered | acked | done | failed) ;; *) usage ;; esac ;;
  reply) peer_ok "$from" && [[ -n "$text" ]] || usage ;;
  say) [[ -n "$id" ]] || usage ;;
  status) [[ -z "$to" ]] || peer_ok "$to" || usage ;;
  check) [[ "$ack_within" =~ ^[0-9]+$ && "$done_within" =~ ^[0-9]+$ ]] || usage ;;
  resend) [[ -n "$id" ]] || usage ;;
  hive-ack) peer_ok "$session" && [[ -n "$follow" && ( -z "$after" || "$after" =~ ^[0-9]+$ ) ]] || usage
    [[ -r "$follow" ]] || { echo "relay.sh: cannot read $follow" >&2; exit 2; } ;;
  hive-guard) [[ ( "$guard" == resume && -n "$new" ) || ( "$guard" == launch && -n "$conflict" ) ]] || usage
    [[ -z "$conflict" || -r "$conflict" ]] || { echo "relay.sh: cannot read $conflict" >&2; exit 2; } ;;
esac

# hive_call SESSION TEXT INTENT: the exact hive_message_session call, as one line.
hive_call() { printf 'hive_message_session %s\n' "$(jq -cn --arg to "$1" --arg text "$2" --arg intent "$3" '{to: $to, text: $text, intent: $intent}')"; }

# hive-guard needs no ledger: the checks Hive's own errors teach (#455).
hive_guard() {
  local raw key="" next=""
  if [[ "$guard" == resume ]]; then
    case "$new" in completed | expired) echo "resume allowed: the run is $new"; return 0 ;; esac
    echo "relay.sh: refusing hive_resume_session on a $new session: it works only on completed or expired runs (HTTP 400 otherwise). Steer a running worker; new work goes to a fresh worker." >&2
    return 3
  fi
  raw=$(<"$conflict")
  if ! grep -qiE '(^|[^0-9])409([^0-9]|$)|idempotency-key was already used' <<<"$raw"; then echo "no idempotency conflict in $conflict"; return 0; fi
  key=$(jq -r 'first(.. | objects | (.idempotencyKey // .idempotency_key // empty)) // empty' <<<"$raw" 2>/dev/null) || key=""
  if [[ -z "$key" && "$raw" =~ (waaagh-[A-Za-z0-9._-]*-[0-9]+) ]]; then key=${BASH_REMATCH[1]}; fi
  if [[ "$key" =~ ^(.*-)([0-9]+)$ ]]; then next="${BASH_REMATCH[1]}$((BASH_REMATCH[2] + 1))"; fi
  echo "409: idempotency key ${key:-(not in the answer)} was already used: that launch request already went out and may have started a worker. List the workers first (hive_workers {repository}); launch again only if none holds this issue, with a new attempt number${next:+ ($next)}."
  return 3
}
if [[ "$cmd" == hive-guard ]]; then hive_guard || exit $?; exit 0; fi
if [[ "$intent" == queue && ( "$new" == idle || "$new" == completed ) ]]; then
  echo "relay.sh: not queueing to $hive: an $new worker takes no other turn, so it never reads a queued message. Steer it while it still runs its own task; new work goes to a fresh worker." >&2
  exit 3
fi
repo=$(orch_repo "$repo")
state=$(orch_state_dir "$repo")
ledger=$state/relay.tsv
now=$(orch_now)
touch "$ledger"

flat() { printf '%s' "$1" | tr '\t\r\n' '   ' | cut -c1-"${2:-200}"; }
rank() { case "$1" in queued) echo 1 ;; delivered) echo 2 ;; acked) echo 3 ;; done | failed) echo 4 ;; *) echo 0 ;; esac; }
row() { awk -F'\t' -v id="$1" '$1 == id' "$ledger"; }
field() { cut -f"$2" <<<"$1"; }
log() { printf '%s\t%s\t%s\t%s\t%s\n' "$(orch_iso "$now")" "$1" "$2" "$3" "$(flat "${4:-}" 300)" >>"$state/relay.log"; }

# transition ID STATE EVIDENCE NOTE: rewrite the row; refuses unknown ids and backward moves.
transition() {
  local r cur
  r=$(row "$1")
  [[ -n "$r" ]] || { echo "relay.sh: unknown id: $1" >&2; return 3; }
  cur=$(field "$r" 3)
  if [[ "$2" == "done" && -z "$3" ]]; then echo "relay.sh: done needs --evidence ($1)" >&2; return 3; fi
  if (($(rank "$2") < $(rank "$cur"))) || [[ "$cur" == "done" || "$cur" == failed ]]; then
    if [[ "$2" == "$cur" ]]; then echo "$1 $cur"; return 0; fi
    echo "relay.sh: $1 is $cur; refusing to move it to $2" >&2; return 3
  fi
  if [[ "$2" == "$cur" ]]; then echo "$1 $cur"; return 0; fi
  awk -F'\t' -v OFS='\t' -v id="$1" -v s="$2" -v t="$now" -v e="$(flat "$3" 300)" \
    '$1 == id { $3 = s; $5 = t; if (e != "") $8 = e } { print }' "$ledger" >"$ledger.tmp.$$" &&
    mv "$ledger.tmp.$$" "$ledger"
  log "$1" "$cur>$2" "$(field "$r" 2)" "${3:-$4}"
  echo "$1 $2"
}

send() {
  local n body
  n=$(awk -F'\t' '$1 ~ /^r[0-9]+$/ { v = substr($1, 2) + 0; if (v > m) m = v } END { print m + 1 }' "$ledger")
  id="r$n"
  [[ -n "$date" ]] || date=$(orch_iso "$now" | cut -c1-10)
  body=""
  if [[ -n "$quote" ]]; then
    body+="Owner ($date), verbatim:"$'\n'
    while IFS= read -r line || [[ -n "$line" ]]; do body+="> $line"$'\n'; done <<<"$quote"
    body+=$'\n'
  fi
  body+="$text"$'\n\n'
  body+="Reply \"ACK $id\" when you take this on and \"DONE $id <evidence: PR, comment or commit URL>\" when it is finished. [relay $id]"
  mkdir -p "$state/relay"
  printf '%s\n' "$body" >"$state/relay/$id.txt"
  printf '%s\t%s\tqueued\t%s\t%s\t%s\t%s\t%s\n' "$id" "$to" "$now" "$now" "${ref:+#$ref}" \
    "$(flat "${quote:+owner: }$text" 120)" "${hive:+$'\t'$intent$'\t'0}" >>"$ledger"
  log "$id" ">queued" "$to" "$text"
  echo "$id"
  if [[ -n "$hive" ]]; then hive_call "$hive" "$body" "$intent"; else printf '%s\n' "$body"; fi
}

# resend: the resend-once rule for a queued Hive message (manage-hive-worker, "Delivery is not
# reading"). Restarts the ack window from now; a second resend is refused.
resend() {
  local r peer st
  r=$(row "$id")
  [[ -n "$r" ]] || { echo "relay.sh: unknown id: $id" >&2; return 3; }
  peer=$(field "$r" 2) st=$(field "$r" 3)
  if [[ "$peer" != hive:* || "$st" != queued ]]; then echo "relay.sh: $id is $st to $peer; resend is for a queued Hive message only" >&2; return 3; fi
  if (($(field "$r" 10) >= 1)); then echo "relay.sh: $id was resent once already; send no more: tell the owner $peer may be stuck" >&2; return 3; fi
  awk -F'\t' -v OFS='\t' -v id="$id" -v t="$now" '$1 == id { $5 = t; $10 = $10 + 1 } { print }' "$ledger" >"$ledger.tmp.$$" &&
    mv "$ledger.tmp.$$" "$ledger"
  log "$id" "resend" "$peer" ""
  echo "$id"
  hive_call "${peer#hive:}" "Same as before ($id); ignore duplicates of it."$'\n\n'"$(<"$state/relay/$id.txt")" "$(field "$r" 9)"
}

# hive_rows FILE: the answer as "after N" then one "msg seq id role text" line per message, fields
# split by \x1f (a tab IFS would merge empty fields). Hive's docs give no JSON shapes, so common spellings are accepted: a bare array or
# messages/digest/items/activity/events/data; seq/sequence/index; id/messageId/message_id;
# role/author/sender/from/kind; text/content/body/message/summary (a string or text parts).
hive_rows() {
  jq -r '
    def txt: if type == "string" then . elif type == "array" then map(txt) | join(" ")
      elif type == "object" then (.text // .content // "" | txt) elif . == null then "" else tostring end;
    def msgs: (if type == "array" then . else (.messages // .digest // .items // .activity // .events // .data // []) end)
      | if type == "array" then map(select(type == "object")) else [] end;
    "after\u001f" + (if type == "object" then (.after // .cursor // .nextAfter // .next_after // "" | tostring) else "" end),
    (msgs[] | ["msg", (.seq // .sequence // .index // "" | tostring),
      (.id // .messageId // .message_id // "" | tostring),
      (.role // .author // .sender // .from // .kind // "" | tostring | ascii_downcase),
      (.text // .content // .body // .message // .summary // "" | txt | gsub("[\t\r\n\u001f]"; " "))] | join("\u001f"))' "$1"
}

hive_ack() {
  local rows peer=hive:$session kind seq mid role body rid st want ev hi=0 shown="" cur="" rc=0 jump=0 dups=$state/relay-hive-dups.tsv
  local -a worker=()
  rows=$(hive_rows "$follow" 2>/dev/null) || { echo "relay.sh: $follow is not a JSON answer" >&2; return 2; }
  touch "$dups"
  while IFS=$'\x1f' read -r kind seq mid role body; do
    if [[ "$kind" == after ]]; then cur=$seq; continue; fi
    if [[ "$seq" =~ ^[0-9]+$ ]] && ((seq > hi)); then hi=$seq shown=$seq; fi
    if [[ "$mid" == unconfirmed-* ]] && ! grep -qxF "$session"$'\t'"$mid" "$dups"; then
      printf '%s\t%s\n' "$session" "$mid" >>"$dups"
      rid=-; if [[ "$body" =~ \[relay\ (r[0-9]+)\] ]]; then rid=${BASH_REMATCH[1]}; fi
      printf 'duplicate\t%s\t%s\t%s\tHive delivered it again; the worker may act on it twice, do not resend\n' "$mid" "$rid" "$peer"
    fi
    # The worker's own turn only: not our message echoed back, not a peer's <hive-session-message>.
    if [[ "$role" =~ ^(assistant|agent|worker)$ && "$body" != *"[relay r"* && "$body" != "<hive-session-message"* ]]; then worker+=(" $body "); fi
  done <<<"$rows"
  while IFS=$'\t' read -r rid st; do
    want="" ev=""
    for body in "${worker[@]+"${worker[@]}"}"; do
      if [[ "$body" =~ DONE[[:space:]]+${rid}[[:space:]:]+([^[:space:]]+) ]]; then want="done" ev=${BASH_REMATCH[1]}; break; fi
      if [[ "$body" =~ ACK[[:space:]]+$rid([^0-9]|$) ]]; then want=acked; continue; fi
      if [[ -z "$want" && "$body" =~ [^A-Za-z0-9_]${rid}[^A-Za-z0-9_] ]]; then want=delivered; fi
    done
    if [[ -n "$want" ]] && (($(rank "$want") > $(rank "$st"))); then transition "$rid" "$want" "$ev" "hive-ack" || rc=3; else echo "$rid $st (no worker reply shows it)"; fi
  done < <(awk -F'\t' -v p="$peer" -v OFS='\t' '$2 == p && ($3 == "queued" || $3 == "delivered" || $3 == "acked") { print $1, $3 }' "$ledger")
  if [[ -z "$shown" && -n "$after" ]]; then shown=$after; fi
  if [[ "$cur" =~ ^[0-9]+$ && -n "$shown" ]] && ((cur > shown)); then
    jump=$((cur - shown))
    printf 'cursor-jump\t%s\tafter=%s\tshown-through=%s\tthe digest skipped %s message(s): read them with hive_get_session_messages {sessionId: "%s", after: %s, limit: %s} before passing after=%s on\n' \
      "$peer" "$cur" "$shown" "$jump" "$session" "$shown" "$((jump > 20 ? 20 : jump))" "$cur"
    return 6
  fi
  return "$rc"
}

reply() {
  local line rid ev r rc=0 seen=0 any
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$line" =~ (^|[^A-Za-z])(ACK|DONE)[[:space:]]+(r[0-9]+)([[:space:]:]+(.*))?$ ]]; then
      rid=${BASH_REMATCH[3]} ev=${BASH_REMATCH[5]}
      r=$(row "$rid")
      if [[ -z "$r" ]]; then echo "relay.sh: unknown id: $rid" >&2; rc=3; continue; fi
      if [[ "$(field "$r" 2)" != "$from" ]]; then
        echo "relay.sh: $rid was sent to $(field "$r" 2), not $from" >&2; rc=3; continue
      fi
      seen=1
      if [[ "${BASH_REMATCH[2]}" == ACK ]]; then
        transition "$rid" acked "" "reply" || rc=3
      else
        transition "$rid" "done" "$ev" "reply" || rc=3
      fi
    fi
  done <<<"$text"
  if ((seen == 0 && rc == 0)); then
    any=$(awk -F'\t' -v p="$from" '$2 == p && $3 != "done" && $3 != "failed"' "$ledger")
    if [[ -n "$any" ]]; then echo "no ACK/DONE line from $from; its open messages stay as they were"; return 5; fi
  fi
  return "$rc"
}

say() {
  local r st peer upd ev age
  r=$(row "$id")
  [[ -n "$r" ]] || { echo "relay.sh: unknown id: $id" >&2; exit 3; }
  st=$(field "$r" 3) peer=$(field "$r" 2) upd=$(field "$r" 5) ev=$(field "$r" 8)
  age=$(((now - upd) / 60))
  case "$st" in
    queued) echo "$id queued to $peer ${age}m ago; no receipt yet, not started" ;;
    delivered) echo "$id delivered to $peer (a turn started on it ${age}m ago); not acknowledged, not done" ;;
    acked) echo "$id acknowledged by $peer ${age}m ago; in progress, not done" ;;
    done) echo "$id done by $peer: $ev" ;;
    failed) echo "$id failed ($peer): not delivered or not acted on; resend or reroute" ;;
  esac
}

status() {
  awk -F'\t' -v OFS='\t' -v now="$now" -v open="$open" -v p="$to" '
    NF >= 7 && (p == "" || $2 == p) && (open == "no" || ($3 != "done" && $3 != "failed")) {
      print $1, $2, $3, int((now - $4) / 60) "m", ($6 == "" ? "-" : $6), $7; n++
    }
    END { if (n == 0) print "no relayed messages" }' "$ledger"
}

check() {
  local out
  out=$(awk -F'\t' -v OFS='\t' -v now="$now" -v a="$ack_within" -v d="$done_within" '
    $2 ~ /^hive:/ && $3 == "queued" {
      if (now - $5 > a * 60) print "overdue-ack", $1, $2, $3, int((now - $5) / 60) "m", $7, ($10 + 0 >= 1 ? "resent-once: tell the owner it may be stuck" : "resend-once: relay.sh resend --id " $1)
      next
    }
    ($3 == "queued" || $3 == "delivered") && now - $4 > a * 60 { print "overdue-ack", $1, $2, $3, int((now - $4) / 60) "m", $7 }
    $3 == "acked" && now - $5 > d * 60 { print "overdue-done", $1, $2, $3, int((now - $5) / 60) "m", $7 }' "$ledger")
  if [[ -n "$out" ]]; then printf '%s\n' "$out"; return 4; fi
  echo "no overdue messages"
}

case "$cmd" in
  send) send ;;
  mark) transition "$id" "$new" "$evidence" "$note" ;;
  reply) reply ;;
  say) say ;;
  status) status ;;
  check) check ;;
  resend) resend ;;
  hive-ack) hive_ack ;;
esac
