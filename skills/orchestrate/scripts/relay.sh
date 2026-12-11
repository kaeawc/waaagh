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
#             read a saved hive_follow answer (its plain-text digest: "Since message N:", one
#             "  you: / tools: / worker: ..." line per message, "after=M") or a saved
#             hive_get_session_messages answer (JSON: messages[] with sequence, role, content;
#             hasMore). Only the worker's own lines move a message: naming its id -> delivered, a
#             line that starts with "ACK <id>" -> acked, one that starts with "DONE <id> <evidence>"
#             (a URL, a #N or a 7-40 hex SHA) -> done; the message showing in the transcript is not
#             proof. Leading markdown ("**", "> ", "- ", "1. ") and evidence in backticks, <...> or
#             a [markdown](link) still count. In a follow digest, which joins consecutive worker
#             messages on one line, a sentence end (". ", "! ", "? ") also starts a line; a DONE
#             clipped or mid-sentence there needs a hive_get_session_messages read. Prints
#             "duplicate ..." once per unconfirmed-... id, and "cursor-jump ..." (exit 6) when the
#             digest's own line (the after= line, not a worker's quote) says "more activity: call
#             again", when after=M passed more messages than it showed since N (or --after; a
#             notice and a reply joined on one worker line count as two), or on a page with
#             hasMore: true.
#   hive-guard resume --state S         exit 0 only when S is archived; else 3
#             (hive_resume_session resumes an archived session only)
#   hive-guard launch --conflict FILE   a saved hive_launch_session answer: on a 409
#             "Idempotency-Key was already used", exit 3 and say to list the workers before a new
#             attempt number; else 0
#   mark --id ID --state delivered|acked|done|failed [--evidence E] [--note N]
#             move a message forward. delivered: the peer started a turn that includes it (seen in
#             its events or reply); acked: the peer said it took it on; done: needs --evidence (a
#             PR, comment or commit URL, or a file:line); failed: it expired, was refused or the
#             peer ended without it. States only move forward.
#   reply --from PEER --text REPLY
#             read a peer's reply and apply every line in it that starts (after markdown) with
#             "ACK <id>" or "DONE <id> <evidence>", for messages sent to PEER; a promise or a
#             negation mid-line moves nothing; prints one "<id> <state>" line per change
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
    # Hive's lifecycle statuses, from the hive MCP tool descriptions (hive_get_session and
    # hive_launch_session): starting, running, ready, canceling, archived, failed.
    # hive_resume_session's own description: "Resume an archived goal session". So archived is the
    # one resumable status; starting, running, ready and canceling are live, and anything else
    # (failed, or a state Hive does not document) is refused rather than guessed at.
    if [[ "$new" == archived ]]; then echo "resume allowed: the session is archived"; return 0; fi
    echo "relay.sh: refusing hive_resume_session on a $new session: it resumes only an archived session (Hive's statuses: starting, running, ready, canceling, archived, failed). Steer a live worker; new work goes to a fresh worker." >&2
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
  local r peer st count intent
  r=$(row "$id")
  [[ -n "$r" ]] || { echo "relay.sh: unknown id: $id" >&2; return 3; }
  peer=$(field "$r" 2) st=$(field "$r" 3)
  if [[ "$peer" != hive:* || "$st" != queued ]]; then echo "relay.sh: $id is $st to $peer; resend is for a queued Hive message only" >&2; return 3; fi
  # A Hive row from the relay.sh before #455 has no intent or resend count: steer, 0 resends.
  count=$(field "$r" 10) intent=$(field "$r" 9)
  if (("${count:-0}" >= 1)); then echo "relay.sh: $id was resent once already; send no more: tell the owner $peer may be stuck" >&2; return 3; fi
  awk -F'\t' -v OFS='\t' -v id="$id" -v t="$now" '$1 == id { $5 = t; if ($9 == "") $9 = "steer"; $10 = $10 + 1 } { print }' "$ledger" >"$ledger.tmp.$$" &&
    mv "$ledger.tmp.$$" "$ledger"
  log "$id" "resend" "$peer" ""
  echo "$id"
  hive_call "${peer#hive:}" "Same as before ($id); ignore duplicates of it."$'\n\n'"$(<"$state/relay/$id.txt")" "${intent:-steer}"
}

# hive_rows FILE: the saved answer as \x1f-separated rows (a tab IFS would merge empty fields):
# "since N", "after M", "more 1" (cut short or hasMore), "latest L", and per message
# "msg SEQ ID ROLE WEIGHT TEXT" (ROLE worker for the worker's own turn; WEIGHT the messages the
# line stands for; TEXT with newlines as \x1e). Two shapes, as Hive documents them:
# - hive_get_session_messages: JSON {messages: [{sequence, id, role, content}], latestSequence,
#   hasMore}; role assistant is the worker; content is a string or text parts (a tool message
#   has content null, so tool output never acks).
# - hive_follow: plain text. A header, "Since message N:", one "  you: ..." / "  tools: Bash ×3"
#   / "  worker: ..." line per message (clipped, no sequence), "after=M", and "more activity:
#   call again" when it was cut short (manage-hive-worker/SKILL.md). "tools: A ×2, B ×1" stands
#   for 3 messages; a worker line of system notices ("⚙ **Disk** ... ⚙ **Memory** ...") for one
#   per notice, as saved answers show.
hive_rows() {
  if jq -e 'type == "object"' "$1" >/dev/null 2>&1; then
    jq -r '
      def txt: if type == "string" then . elif type == "array" then map(txt) | join("\n")
        elif type == "object" then (.text // "" | txt) else "" end;
      if (.messages | type) != "array" then error("not a hive_get_session_messages answer") else . end
      | "json",
        (if .hasMore == true then "more\u001f1" else empty end),
        (if .latestSequence != null then "latest\u001f" + (.latestSequence | tostring) else empty end),
        (.messages[] | select(type == "object") | ["msg", (.sequence // "" | tostring),
          (.id // .messageId // "" | tostring),
          (.role // "" | tostring | ascii_downcase | if . == "assistant" then "worker" else . end), "1",
          (.content | txt | gsub("[\t\r\u001f]"; " ") | gsub("\n"; "\u001e"))] | join("\u001f"))' "$1"
    return
  fi
  awk '
    function w(s, t, n) {
      n = 0
      while (match(s, /×[0-9]+/)) { t = substr(s, RSTART, RLENGTH); gsub(/[^0-9]/, "", t); n += t; s = substr(s, RSTART + RLENGTH) }
      return n > 0 ? n : 1
    }
    { sub(/\r$/, "") }
    /^Since message [0-9]+:/ { n = $3; sub(/:.*/, "", n); print "since\037" n; ok = 1; seen = 1; next }
    /^after=[0-9]+/ { v = substr($0, 7); sub(/[^0-9].*/, "", v); print "after\037" v; ok = 1 }
    /^  [a-z]+: / {
      label = substr($0, 3); sub(/:.*/, "", label); body = substr($0, length(label) + 5)
      gsub(/\037/, " ", body)
      weight = 1
      if (label == "tools") weight = w(body)
      if (label == "worker" && index(body, "⚙")) {
        # One message per notice, one for a reply before the first notice, and one for a reply
        # joined after a notice (text past the notice sentence: "⚙ **Disk** Grown. Running tests.").
        k = split(body, part, /⚙/); weight = k - 1
        if (part[1] ~ /[^ ]/) weight++
        for (i = 2; i <= k; i++) if (part[i] ~ /[.!?)] +[^ ]/) weight++
      }
      print "msg\037\037\037" label "\037" weight "\037" body
      if (label == "you") next
      msg = 1
    }
    # The cut-short hint is a line of the digest itself (the after= line, or a line of its own
    # after "Since message"); a worker line quoting it is not the signal, nor is the title.
    !msg && (/^after=[0-9]/ || seen) && tolower($0) ~ /more activity|call again/ { print "more\0371" }
    { msg = 0 }
    END { if (!ok) exit 3 }' "$1"
}

# evidence_ok WORD: a DONE line names real evidence: a URL, a #N, or a 7-40 hex commit SHA.
# A clipped word (ending in …) is not evidence.
evidence_ok() { [[ "$1" != *"…"* ]] && [[ "$1" =~ ^https?://[^[:space:]]+$ || "$1" =~ ^#[0-9]+$ || "$1" =~ ^[0-9a-fA-F]{7,40}$ ]]; }

# md_lead LINE: sets md to LINE without leading blanks and markdown (a "> " quote, a "- ", "* ",
# "+ " or "1. " list mark, a "## " heading, "**", "__", "*", "_" or a backtick), so "**ACK r1**",
# "> ACK r1" and "- DONE r1 #9" start with ACK or DONE.
md_lead() {
  local prev
  md=$1
  while :; do
    prev=$md
    md=${md#"${md%%[![:space:]]*}"}
    case "$md" in
      '>'* | '*'* | '_'* | '`'* | '+ '* | '- '*) md=${md:1} ;;
      '#'*) [[ "$md" =~ ^#{1,6}[[:space:]] ]] && md=${md#"${md%%[!#]*}"} ;;
      [0-9]*) [[ "$md" =~ ^[0-9]+[.\)][[:space:]] ]] && md=${md#*[.\)]} ;;
    esac
    [[ "$md" != "$prev" ]] || break
  done
}

# done_ev REST: sets ev to the evidence word that opens REST (the text after "DONE rN"), unwrapped
# from markdown: "[PR 9](URL)" or "<URL>" gives URL, "`0a1b2c3`" or "**#9**" the word inside, and
# trailing punctuation goes. The caller still checks it with evidence_ok.
done_ev() {
  local link='^\[[^]]*\]\(<?([^)[:space:]>]+)>?\)'
  if [[ "$1" =~ $link ]]; then ev=${BASH_REMATCH[1]}; return; fi
  ev=${1%%[[:space:]]*}
  while [[ "$ev" == [\`*_\<\(\[]* ]]; do ev=${ev:1}; done
  while [[ "$ev" == *[\`*_\>\)\].,\;:!?] ]]; do ev=${ev%?}; done
}

hive_ack() {
  local rows peer=hive:$session kind seq mid role weight body rid st want ev md line hi="" since="" cur="" latest="" more=0 json=0 count=0 shown="" rc=0 jump=0 dups=$state/relay-hive-dups.tsv
  local -a worker=() lines=()
  rows=$(hive_rows "$follow" 2>/dev/null) || { echo "relay.sh: $follow is not a hive_follow or hive_get_session_messages answer" >&2; return 2; }
  touch "$dups"
  while IFS=$'\x1f' read -r kind seq mid role weight body; do
    case "$kind" in
      since) since=$seq; continue ;;
      after) cur=$seq; continue ;;
      latest) latest=$seq; continue ;;
      more) more=1; continue ;;
      json) json=1; continue ;;
      msg) ;;
      *) continue ;;
    esac
    count=$((count + weight))
    if [[ "$seq" =~ ^[0-9]+$ ]] && ((seq > ${hi:-0})); then hi=$seq; fi
    if [[ "$mid" == unconfirmed-* ]] && ! grep -qxF "$session"$'\t'"$mid" "$dups"; then
      printf '%s\t%s\n' "$session" "$mid" >>"$dups"
      rid=-; if [[ "$body" =~ \[relay\ (r[0-9]+)\] ]]; then rid=${BASH_REMATCH[1]}; fi
      printf 'duplicate\t%s\t%s\t%s\tHive delivered it again; the worker may act on it twice, do not resend\n' "$mid" "$rid" "$peer"
    fi
    # The worker's own turn only: not our message echoed back, not a peer's <hive-session-message>.
    if [[ "$role" == worker && "$body" != *"[relay r"* && "$body" != "<hive-session-message"* ]]; then worker+=("$body"); fi
  done <<<"$rows"
  while IFS=$'\t' read -r rid st; do
    want=""
    ev=""
    for body in "${worker[@]+"${worker[@]}"}"; do
      # Naming the id anywhere shows the worker read it; ACK and DONE count only at a line's start,
      # so a promise ("I will reply DONE r1 ..."), a negation ("cannot ACK r1") or a clipped reply
      # ("DONE r1 …") is at most delivered.
      if [[ -z "$want" && " $body " =~ [^A-Za-z0-9_]${rid}[^A-Za-z0-9_] ]]; then want=delivered; fi
      # A follow digest puts each message on one line and joins consecutive worker messages with
      # a space, so there a message can also start after a sentence end (". ", "! ", "? ").
      if ((!json)); then body=${body//. /.$'\x1e'} body=${body//! /!$'\x1e'} body=${body//\? /?$'\x1e'}; fi
      IFS=$'\x1e' read -r -a lines <<<"$body"
      for line in "${lines[@]+"${lines[@]}"}"; do
        md_lead "$line"
        if [[ "$md" =~ ^DONE[[:space:]]+${rid}[*_\`]*[[:space:]:]+(.*)$ ]]; then
          done_ev "${BASH_REMATCH[1]}"
          if evidence_ok "$ev"; then want="done"; break 2; fi
          ev=""
        fi
        if [[ "$md" =~ ^ACK[[:space:]]+${rid}([^0-9]|$) ]]; then want=acked; fi
      done
    done
    if [[ -n "$want" ]] && (($(rank "$want") > $(rank "$st"))); then transition "$rid" "$want" "$ev" "hive-ack" || rc=3; else echo "$rid $st (no worker reply shows it)"; fi
  done < <(awk -F'\t' -v p="$peer" -v OFS='\t' '$2 == p && ($3 == "queued" || $3 == "delivered" || $3 == "acked") { print $1, $3 }' "$ledger")
  if ((json)); then
    # hive_get_session_messages: hasMore true means this page stopped short of the transcript.
    ((more)) || return "$rc"
    shown=${hi:-${after:-0}}
    printf 'cursor-jump\t%s\tlatest=%s\tshown-through=%s\ta partial page (hasMore: true): read the rest with hive_get_session_messages {sessionId: "%s", after: %s} before acting on it\n' \
      "$peer" "${latest:-?}" "$shown" "$session" "$shown"
    return 6
  fi
  # hive_follow: the digest's own cursor first, else the one sent. No sequence, no count check.
  since=${since:-$after}
  if [[ -n "$since" ]]; then shown=$((since + count)); fi
  if [[ "$cur" =~ ^[0-9]+$ && -n "$shown" ]] && ((cur > shown)); then jump=$((cur - shown)); fi
  if ((jump > 0)); then
    printf 'cursor-jump\t%s\tafter=%s\tshown-through=%s\tthe digest skipped %s message(s): read them with hive_get_session_messages {sessionId: "%s", after: %s, limit: %s} before passing after=%s on\n' \
      "$peer" "$cur" "$shown" "$jump" "$session" "$shown" "$((jump > 20 ? 20 : jump))" "$cur"
    return 6
  fi
  if ((more)); then
    printf 'cursor-jump\t%s\tafter=%s\tshown-through=%s\tthe digest was cut short (more activity: call again): read the rest with hive_get_session_messages {sessionId: "%s", after: %s} before passing after=%s on\n' \
      "$peer" "${cur:-?}" "${shown:-?}" "$session" "${shown:-<the last sequence you read>}" "${cur:-?}"
    return 6
  fi
  return "$rc"
}

reply() {
  local line md rid ev r rc=0 seen=0 any
  while IFS= read -r line || [[ -n "$line" ]]; do
    # Only a line that starts with ACK or DONE (after markdown), as hive-ack reads a worker: a
    # promise ("I will reply DONE r1 ...") or a negation ("cannot ACK r1") moves nothing.
    md_lead "$line"
    if [[ "$md" =~ ^(ACK|DONE)[*_\`]*[[:space:]]+(r[0-9]+)[*_\`]*([[:space:]:]+(.*))?$ ]]; then
      rid=${BASH_REMATCH[2]} ev=${BASH_REMATCH[4]}
      r=$(row "$rid")
      if [[ -z "$r" ]]; then echo "relay.sh: unknown id: $rid" >&2; rc=3; continue; fi
      if [[ "$(field "$r" 2)" != "$from" ]]; then
        echo "relay.sh: $rid was sent to $(field "$r" 2), not $from" >&2; rc=3; continue
      fi
      seen=1
      if [[ "$md" == ACK* ]]; then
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
