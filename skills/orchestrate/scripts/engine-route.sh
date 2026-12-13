#!/usr/bin/env bash
# Engine router (#457): one plan that gives each open issue to one engine (a local lane, a Hive
# worker or a cloud routine) or holds it, reading every engine's claims from one place, so two
# engines never take one issue and no registry file gets a third writer. Read-only: it prints the
# plan and writes nothing; the caller claims each assignment (lane-claim.sh add --agent
# hive:<session> / cloud:<trigger>) and dispatches it.
#
# Usage: engine-route.sh plan --free local=N,hive=M,cloud=K [--repo OWNER/REPO]
#                             [--issues FILE] [--prs FILE] [--order M1,M2,...]
#                             [--lead SECONDS] [--stagger SECONDS] [--limit N]
#                             [--hive-workers FILE | --hive-running SPEC] [--hive-pool DIR]
#   plan    prints one line per open issue, in the order read:
#             assign #N <local|hive|cloud> <reason>
#             hold #N <reason>
#   --free     free slots per engine (an engine left out has none), e.g. local=2,hive=1,cloud=3.
#              hive=auto asks the account's Hive pool (#718): `hive-pool.sh free --repo` with
#              --hive-workers (a saved hive_workers answer) or --hive-running (owner/repo=N,...), and
#              --hive-pool passed through; one of those two is then required (skills/orchestrate/hive-pool.md)
#   --issues   a JSON array in the shape of `gh issue list --json number,title,labels,milestone`
#              (milestone: {title} or null) instead of reading the open issues from GitHub
#   --prs      a JSON array in the shape of `gh pr list --json number,title,body,closingIssuesReferences`
#              instead of reading the open PRs from GitHub
#   --order    the owner's milestone order (comma-separated titles); default the lines of
#              <state dir>/milestone-order (`#` comments and blank lines skipped). With an order,
#              the current milestone is the first one that still has an open issue, and every
#              issue outside it is held; when none has, every issue is held until the owner names
#              the next milestone.
#   --lead, --stagger   cloud run_once_at: the first cloud assignment runs at the later of now +
#              --lead (default 60) and the latest live dispatch in cloud-sessions.tsv + --stagger
#              (default 20), each later one --stagger seconds after the one before
#   --limit    open issues read from GitHub (default 300)
# Rules, checked in this order for each issue:
#   1. not actionable: a label from issue-route.sh's skip list (physical-device, needs-human,
#      blocked, desktop, epic, needs-decision, the verify-on-main label), route:parked, or a label
#      in <state dir>/route-exclude. Held.
#   2. route: no route label, or both a needs-local:* label and cloud-ready, is held (route it with
#      issue-route.sh). needs-local:* (device, macOS, measurement work) goes only to local;
#      cloud-ready (Linux-able, code-only work) only to Hive or the cloud.
#   3. milestone order (above).
#   4. an open PR covers it (closing references, or "close(s|d)/fix(es|ed)/resolve(s|d)/part of #N"
#      in its title or body): held.
#   5. claims, across every engine: an active row of <state dir>/lanes.tsv on the issue (any agent:
#      a local lane, hive:<session>, cloud:<trigger>) or a live (not expired) dispatch of it in
#      <state dir>/cloud-sessions.tsv holds it for every engine.
#   6. files: the paths it is likely to touch, from <state dir>/issue-files.tsv
#      (`N<TAB>path[,path...]`; no row: no file check). A path that matches a registry pattern
#      (merge-sensitive.sh's: <state dir>/merge-sensitive and ORCHESTRATE_MERGE_SENSITIVE; `/` at the
#      end is a directory prefix, else a glob where `*` also matches `/`) may have at most 2 active
#      writers: active lanes plus this plan's earlier assignments; a third is held. Any other path
#      that overlaps an active lane's files, or an earlier assignment's, is held.
#   7. a free slot: local for needs-local:*; for cloud-ready, whichever of Hive and the cloud has
#      more free slots left (Hive on a tie). None left: held.
# Env: ORCHESTRATE_STATE_DIR, ORCHESTRATE_MERGE_SENSITIVE, ORCHESTRATE_VERIFY_ON_MAIN_LABEL,
#      ORCHESTRATE_NOW (tests only)
# Exit: 0 ok | 2 usage, or hive=auto could not be computed (hive-pool.sh's message) | 5 the open
#       issues or PRs could not be read
set -euo pipefail
# This script's directory with no subshell or dirname process: every script start pays for it (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"
orch_gh_priority low

case "${1:-}" in
  -h | --help) orch_usage; exit 0 ;;
  plan) shift ;;
  *) echo "engine-route.sh: unknown command: ${1:-<none>}" >&2; orch_usage >&2; exit 2 ;;
esac
repo="" free="" hive_workers="" hive_running="" hive_running_set=no hive_pool="" issues_file="" prs_file="" order="" order_set=no lead=60 stagger=20 limit=300
while (($#)); do
  case "$1" in
    --repo) repo=${2:-}; shift 2 ;;
    --free) free=${2:-}; shift 2 ;;
    --issues) issues_file=${2:-}; shift 2 ;;
    --prs) prs_file=${2:-}; shift 2 ;;
    --order) order=${2:-}; order_set=yes; shift 2 ;;
    --lead) lead=${2:-}; shift 2 ;;
    --stagger) stagger=${2:-}; shift 2 ;;
    --limit) limit=${2:-}; shift 2 ;;
    --hive-workers) hive_workers=${2:-}; shift 2 ;;
    --hive-running) hive_running=${2:-}; hive_running_set=yes; shift 2 ;;
    --hive-pool) hive_pool=${2:-}; shift 2 ;;
    -h | --help) orch_usage; exit 0 ;;
    *) echo "engine-route.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done
usage_err() { echo "engine-route.sh: $1" >&2; exit 2; }
[[ -n "$free" ]] || usage_err "plan needs --free local=N,hive=M,cloud=K"
f_local=0 f_hive=0 f_cloud=0 hive_auto=no
IFS=, read -r -a pairs <<<"$free"
seen=" "
for p in "${pairs[@]}"; do
  [[ "$seen" != *" ${p%%=*} "* ]] || usage_err "--free names ${p%%=*} twice: $free"
  seen+="${p%%=*} "
  if [[ "$p" == hive=auto ]]; then hive_auto=yes; continue; fi
  [[ "$p" =~ ^(local|hive|cloud)=([0-9]+)$ ]] || usage_err "--free takes local=N,hive=M,cloud=K, not: $p"
  printf -v "f_${BASH_REMATCH[1]}" '%d' "$((10#${BASH_REMATCH[2]}))"
done
if [[ "$hive_auto" == yes ]]; then
  [[ -n "$hive_workers" || "$hive_running_set" == yes ]] || usage_err "hive=auto needs --hive-workers FILE or --hive-running OWNER/REPO=N,..."
  [[ -z "$hive_workers" || "$hive_running_set" == no ]] || usage_err "give --hive-workers or --hive-running, not both"
elif [[ -n "$hive_workers" || "$hive_running_set" == yes || -n "$hive_pool" ]]; then
  usage_err "--hive-workers, --hive-running and --hive-pool go with --free hive=auto"
fi
for v in lead stagger limit; do
  [[ "${!v}" =~ ^[0-9]+$ ]] || usage_err "--$v must be a whole number"
done
for f in "$issues_file" "$prs_file"; do
  [[ -z "$f" || -r "$f" ]] || usage_err "cannot read $f"
done

repo=$(orch_repo "$repo")
state=$(orch_state_dir "$repo")
if [[ "$hive_auto" == yes ]]; then
  hp=(free --repo "$repo")
  if [[ -n "$hive_workers" ]]; then hp+=(--workers "$hive_workers"); else hp+=(--running "$hive_running"); fi
  [[ -z "$hive_pool" ]] || hp+=(--pool "$hive_pool")
  f_hive=$("$here/hive-pool.sh" "${hp[@]}") && [[ "$f_hive" =~ ^[0-9]+$ ]] ||
    usage_err "hive=auto: hive-pool.sh ${hp[*]} gave no number"
fi
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# Inputs, each as a file: a repository-sized list never travels as a jq argument (#121).
if [[ -n "$issues_file" ]]; then
  cp "$issues_file" "$work/issues.json"
elif ! "$here/gh-issues.sh" issues --repo "$repo" --fields number,title,labels,milestone --limit "$limit" >"$work/issues.json"; then
  echo "engine-route.sh: the open issues could not be read" >&2; exit 5
fi
if [[ -n "$prs_file" ]]; then
  cp "$prs_file" "$work/prs.json"
elif ! "$here/gh-issues.sh" prs-open --repo "$repo" --fields number,title,body,closingIssuesReferences --limit 300 >"$work/prs.json"; then
  echo "engine-route.sh: the open PRs could not be read" >&2; exit 5
fi
for f in issues prs; do
  jq -e 'type == "array"' "$work/$f.json" >/dev/null 2>&1 || { echo "engine-route.sh: the $f list is not a JSON array" >&2; exit 5; }
done

# list_file FILE: its lines with `#` comments, blank lines and surrounding blanks dropped.
list_file() { [[ ! -f "$1" ]] || sed -e 's/\r$//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' "$1" | grep -v -e '^$' -e '^#' || true; }
skip=(physical-device needs-human blocked desktop epic needs-decision "${ORCHESTRATE_VERIFY_ON_MAIN_LABEL:-verify-on-main}" route:parked)
{ printf '%s\n' "${skip[@]}"; list_file "$state/route-exclude"; } >"$work/skip"
if [[ "$order_set" == yes ]]; then tr ',' '\n' <<<"$order" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' | grep -v '^$' >"$work/order" || true
else list_file "$state/milestone-order" >"$work/order"; fi
{ list_file "$state/merge-sensitive"; tr ',' '\n' <<<"${ORCHESTRATE_MERGE_SENSITIVE:-}" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' | grep -v -e '^$' -e '^#' || true; } >"$work/registry"
touch "$state/lanes.tsv" "$state/cloud-sessions.tsv" "$state/issue-files.tsv"
# Live cloud dispatches, as cloud-dispatch.sh keeps them: issue<TAB>trigger<TAB>run_at, the last
# dispatch of each issue that no later "expired" row ended; repair rows are not dispatches.
awk -F'\t' -v OFS='\t' '$1 == "" || $5 == "repair" { next }
  !($1 in seen) { seen[$1] = 1; ord[++m] = $1 }
  $5 == "expired" { delete t[$1]; next }
  { t[$1] = $2; r[$1] = $3 }
  END { for (i = 1; i <= m; i++) { k = ord[i]; if (k in t) print k, t[k], r[k] } }' "$state/cloud-sessions.tsv" >"$work/cloud"

jq -rn --slurpfile issues "$work/issues.json" --slurpfile prs "$work/prs.json" \
  --rawfile skip "$work/skip" --rawfile order "$work/order" --rawfile registry "$work/registry" \
  --rawfile lanes "$state/lanes.tsv" --rawfile cloud "$work/cloud" --rawfile files "$state/issue-files.tsv" \
  --argjson local "$f_local" --argjson hive "$f_hive" --argjson cloudn "$f_cloud" \
  --argjson now "$(orch_now)" --argjson lead "$lead" --argjson stagger "$stagger" '
  def lines: split("\n") | map(sub("\r$"; "")) | map(select(length > 0));
  def list: split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(length > 0));
  def overlaps($a; $b): $a == $b or ($a | endswith("/") and ($b | startswith($a))) or ($b | endswith("/") and ($a | startswith($b)));
  # A registry pattern: a directory prefix when it ends in "/", else a glob where * also matches /.
  def glob_re: "^" + (gsub("(?<c>[.+^$(){}|\\[\\]\\\\])"; "\\\(.c)") | gsub("\\*"; ".*") | gsub("\\?"; ".")) + "$";
  def hits($pat; $path):
    if ($pat | endswith("/")) then ($path | startswith($pat)) or ($path | endswith("/") and ($pat | startswith($path)))
    else ($path | test($pat | glob_re)) or ($path | endswith("/") and ($pat | startswith($path))) end;
  def iso($t): $t | todate;
  ($skip | lines) as $skip
  | ($order | lines) as $order
  | ($registry | lines) as $reg
  | [$lanes | lines[] | select(startswith("#") | not) | split("\t")
      | select(length >= 6 and (.[5] | IN("done", "merged", "closed", "abandoned") | not))
      | {wt: .[0], issues: (.[2] | list), files: (.[3] | list), agent: (if .[4] == "" or .[4] == "-" then "local" else .[4] end)}] as $active
  | [$cloud | lines[] | split("\t") | {issue: .[0], trigger: .[1], at: (.[2] // "")}] as $live
  | (reduce ($files | lines[] | select(startswith("#") | not) | split("\t") | select(length >= 2)) as $r
      ({}; .[$r[0] | gsub("^\\s+|\\s+$"; "")] = ($r[1] | list))) as $want
  | ($issues[0]) as $all
  | ($order | map(. as $m | select(any($all[]; .milestone.title? == $m))) | first // null) as $current
  # The first cloud slot: now + lead, or after the latest live dispatch.
  | ([$live[].at | select(test("^[0-9]{4}-")) | try fromdateiso8601 catch empty] | max) as $last
  | ([$now + $lead, (if $last then $last + $stagger else 0 end)] | max) as $first
  | ($prs[0] | map(. as $p | ((($p.title // "") + " " + ($p.body // ""))) as $text
      | {n: $p.number, refs: ([($p.closingIssuesReferences // [])[].number | tostring]
          + [$text | scan("(?i)\\b(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?|part of)\\s*:?\\s+#(\\d+)") | .[0]])})) as $pr
  | reduce $all[] as $i ({free: {local: $local, hive: $hive, cloud: $cloudn}, taken: [], k: 0, out: []};
      ($i.number | tostring) as $n
      | [($i.labels // [])[] | if type == "object" then .name else . end] as $labels
      | ([$labels[] | select(startswith("needs-local:"))]) as $loc
      | ($labels | index("cloud-ready") != null) as $cr
      | ($want[$n] // []) as $paths
      | (first($labels[] | select(. as $l | $skip | index($l))) // null) as $skipped
      | (first($pr[] | select(.refs | index($n))) // null) as $inpr
      | (first($active[] | select(.issues | index($n))) // null) as $lane
      | (first($live[] | select(.issue == $n)) // null) as $disp
      | ($active + .taken) as $writers
      | (first($paths[] as $f | $reg[] as $pat | select(hits($pat; $f))
          | select([$writers[] | select(any(.files[]; hits($pat; .)))] | length >= 2) | $pat) // null) as $full
      | (first($paths[] as $f | select(any($reg[]; hits(.; $f)) | not)
          | $writers[] as $w | $w.files[] | select(overlaps(.; $f))
          | "file \($f) claimed by " + (if $w.wt then "lane \($w.wt) (\($w.agent))" else "#\($w.n) in this plan (\($w.agent))" end)) // null) as $clash
      | (if ($loc | length) > 0 then "local"
         elif .free.hive >= .free.cloud then "hive" else "cloud" end) as $engine
      | (if $skipped then "hold #\($n) not actionable (\($skipped))"
         elif ($loc | length) == 0 and ($cr | not) then "hold #\($n) unrouted: route it first (issue-route.sh)"
         elif ($loc | length) > 0 and $cr then "hold #\($n) two routes (\(($loc + ["cloud-ready"]) | join(","))): issue-route.sh set one"
         elif ($order | length) > 0 and $current == null then "hold #\($n) every milestone in the order is done: ask the owner for the next"
         elif ($order | length) > 0 and $i.milestone.title? != $current then "hold #\($n) outside the current milestone (\($current))"
         elif $inpr then "hold #\($n) in open PR #\($inpr.n)"
         elif $lane then "hold #\($n) claimed by \($lane.agent) (lane \($lane.wt))"
         elif $disp then "hold #\($n) claimed by cloud:\($disp.trigger) (dispatched \($disp.at))"
         elif $full then "hold #\($n) registry \($full) already has 2 writers"
         elif $clash then "hold #\($n) \($clash)"
         elif .free[$engine] > 0 then null
         elif $engine == "local" then "hold #\($n) no free local slot"
         else "hold #\($n) no free hive or cloud slot" end) as $hold
      | if $hold then .out += [$hold]
        else .free[$engine] -= 1
          | .taken += [{n: $n, files: $paths, agent: $engine}]
          | if $engine == "cloud" then
              .out += ["assign #\($n) cloud cloud-ready, run_once_at \(iso($first + .k * $stagger))"] | .k += 1
            elif $engine == "local" then .out += ["assign #\($n) local \($loc | join(","))"]
            else .out += ["assign #\($n) hive cloud-ready"] end
        end)
  | .out[]'
