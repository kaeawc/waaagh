#!/usr/bin/env bash
# Act on duplicate open PRs (#556): the merge pass's one `supersede-check.sh --open` read per pass,
# turned into a label, an exclusion and one line per pair for the owner. Nothing is ever closed:
# closing a PR is outward-facing and not quietly reversible, so that stays the owner's call.
# A step of its own, not a pr-ready.sh flag: pr-ready.sh is read-only, and this writes labels.
#
# Usage: supersede-label.sh pass [--repo OWNER/REPO] [--dry-run]
#        supersede-label.sh report [--repo OWNER/REPO]
#   pass    run `supersede-check.sh --open` (one read) and, for each SUPERSEDED-CANDIDATE PR and
#           every PR of a CONFLICT, put the `superseded-candidate` label on it (the label is
#           created with --force first, as device-recheck.sh and verify-on-main.sh do) and print
#           `exclude <n>`: the merge pass holds it out of READY and merging (`pr-ready.sh --hold`,
#           and `--exclude-label superseded-candidate` for every other caller), and no review is
#           dispatched for a labelled PR. A CONFLICT (each PR says it supersedes the other) holds
#           both: neither is known to be the duplicate, so the owner picks. Then one line per pair,
#           with when the hold began:
#             superseded-candidate: PR #A duplicates PR #B for #N — close #A? (held since ISO)
#             superseded-conflict: PRs #A and #B each say they supersede the other — hold both; close one? (held since ISO)
#             (three or more: "PRs #A, #B and #C say they supersede each other in a cycle")
#           The superseding PR (#B) is never touched.
#   Release, on the next pass, with no sticky state beyond the label and its record:
#           - the owner removes the label: `released <n> label removed by the owner` and the PR is
#             merged and reviewed again; the record is kept (`released`) while that same pair is
#             still reported, so the label is not put back; a different pair labels it again, with
#             `relabelled <n> by KEY; the owner released it for KEY...: remove the label again to
#             release it` (#578: a newer PR joining the chain changes the pair key).
#           - a PR still held under one pair and reported under a new one (a newer PR joined the
#             chain, so `sup:P:Q` became `sup:P:R`): the new pair keeps the PR's hold, since and
#             all, with no second label write (#578); the old pair is carried.
#           - the pair is no longer reported: one batched read of the states of every such PR and
#             its rivals (and the PR's labels) decides:
#             - the PR itself closed or merged (the owner closed the duplicate): nothing printed,
#               the record dropped;
#             - the rival merged (for a CONFLICT, any other member): still a duplicate, of a merged
#               PR now; the label and record are kept, `exclude <n>` and
#               `superseded-candidate: PR #A duplicates merged PR #B for #N — close #A? (held since ISO)`
#               printed, until the owner closes #A or removes the label (then `released <n> label
#               removed by the owner` and the record dropped);
#             - the rival closed without merging, or is still open (a "Supersedes" line or the
#               closing link was edited away): the label is removed and `released <n> no longer a
#               duplicate` printed.
#             A PR in several gone pairs is settled once over all of them: any pair whose rival
#             merged keeps it held, and the label comes off only when every pair releases it (one
#             `released <n> no longer a duplicate (KEY KEY...)` line, one DELETE).
#             That read failing keeps every such label and record (`warn: ...`, retried next pass).
#           Reading whether the owner removed a label costs one more read (the open issues with
#           the label), made only when a labelled PR is still reported; a pass with no duplicates
#           and no records makes the one supersede read and writes nothing.
#   report  local only, no GitHub call: the pair lines of the PRs labelled now (for the tick).
#   --dry-run  label nothing, write no record; print what the pass would exclude.
# Records: <state dir>/superseded, one `pr<TAB>key<TAB>labelled|released|carried<TAB>since<TAB>line` row
#   per PR and pair (key `sup:P:Q` or `conflict:A,B[,...]`); `carried`: a labelled pair no longer
#   reported while another pair still holds the PR, kept out of `report` and settled with the PR's
#   other records once none is reported. A label write that fails is warned
#   (`warn ...`) and retried next pass; the PR is still excluded this pass, and the owner's
#   `released` records for it are kept, so the retry still prints `relabelled` (#596). A pass holds a flock
#   on <state dir>/superseded.lock from reading the records to writing them (#578), waited for
#   up to 30 s (SUPERSEDE_LABEL_LOCK_WAIT), so two concurrent passes never both act on the same
#   records (a wrong `released` line); not taken in time: `unknown: ...`, exit 3, nothing changed.
# Supersede status unknown (the read failed): `unknown: ...`, exit 3, nothing labelled, released
#   or swept. The merge pass prints it as one warning and goes on: the labels already on PRs still
#   exclude them, so only a duplicate formed during the failure can be merged. GraphQL refused
#   (api=rest; `gh pr list` needs it): `unknown: ...`, exit 4, no read; the merge pass goes on the
#   same way, with a note.
# Exit: 0 nothing excluded | 10 at least one `exclude` | 2 usage | 3 unknown (read failed) |
#   4 not available over REST
set -euo pipefail
# This script's directory with no subshell or dirname process: every script start pays for it (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"
orch_gh_priority normal

cmd=${1:-}
case "$cmd" in
  pass | report) shift ;;
  -h | --help) orch_usage; exit 0 ;;
  *) echo "usage: supersede-label.sh pass|report [--repo OWNER/REPO] [--dry-run]" >&2; exit 2 ;;
esac
repo="" dry=no
while (($#)); do
  case "$1" in
    --repo) repo=${2:?}; shift 2 ;;
    --dry-run) dry=yes; shift ;;
    *) echo "supersede-label.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done
repo=$(orch_repo "$repo")
state=$(orch_state_dir "$repo")
file="$state/superseded" label=superseded-candidate

if [[ "$cmd" == report ]]; then
  awk -F'\t' '$3 == "labelled" && !seen[$5]++ { print $5 " (held since " $4 ")" }' "$file" 2>/dev/null || true
  exit 0
fi

api=$(orch_gh_api supersede-label.sh) || exit 2
if [[ "$api" == rest ]]; then echo "unknown: supersede-check.sh --open needs GraphQL (api=rest); only existing labels exclude"; exit 4; fi
rc=0; out=$(orch_run supersede-check.sh --open --repo "$repo" 2>&1) || rc=$?
if ((rc != 0 && rc != 10)); then echo "unknown: supersede-check.sh --open exit $rc: $(head -n 1 <<<"$out"); nothing changed"; exit 3; fi

# now: this pass's "pr<TAB>key<TAB>line" rows, from the check's output.
now=$(awk '
  /^SUPERSEDED-CANDIDATE pr=#[0-9]+ issue=[^ ]+ by=#[0-9]+$/ {
    p = substr($2, 5); i = substr($3, 7); q = substr($4, 5)
    f = (i == "#-") ? "" : " for " i
    printf "%s\tsup:%s:%s\tsuperseded-candidate: PR #%s duplicates PR #%s%s — close #%s?\n", p, p, q, p, q, f, p
  }
  /^CONFLICT( pr=#[0-9]+)+$/ {
    n = NF - 1; key = ""; names = ""
    for (k = 2; k <= NF; k++) { m[k] = substr($k, 5); key = key (k > 2 ? "," : "") m[k] }
    for (k = 2; k <= NF; k++) names = names (k == 2 ? "" : (k == NF ? " and " : ", ")) "#" m[k]
    line = (n == 2) ? "PRs " names " each say they supersede the other" : "PRs " names " say they supersede each other in a cycle"
    for (k = 2; k <= NF; k++) printf "%s\tconflict:%s\tsuperseded-conflict: %s — hold both; close one?\n", m[k], key, line
  }' <<<"$out")
# One pass at a time from here to the record write (#578); the kernel drops the flock at exit.
{ exec 9>>"$file.lock"; } 2>/dev/null || { echo "unknown: cannot open $file.lock; nothing changed"; exit 3; }
perl -MFcntl=:flock -e '$SIG{ALRM} = sub { exit 1 }; alarm($ENV{SUPERSEDE_LABEL_LOCK_WAIT} || 30); open(my $f, ">&=", 9) or exit 1; flock($f, LOCK_EX) or exit 1' ||
  { echo "unknown: another supersede-label.sh pass holds $file.lock; nothing changed"; exit 3; }
old=$(cat "$file" 2>/dev/null || true)
nowts=$(orch_iso "$(orch_now)")

# The PRs that carry the label now: read only when a PR labelled on an earlier pass is still
# reported, under the same pair or a new one (#578).
carrying="" lab_ok=yes
still=$(awk -F'\t' 'NR == FNR { k[$1] = 1; next } ($3 == "labelled" || $3 == "carried") && $1 in k { print $1 }' <(printf '%s\n' "$now") <(printf '%s\n' "$old"))
if [[ -n "$still" ]]; then
  carrying=$("$here/gh-read.sh" --tries 3 -- api --paginate "repos/$repo/issues?labels=$label&state=open&per_page=100" --jq '.[].number' 2>/dev/null) ||
    { lab_ok=no; echo "warn: the PRs labelled $label could not be read; labelled PRs stay excluded"; }
fi
has_label() { [[ "$lab_ok" == no ]] || grep -qx "$1" <<<"$carrying"; }

created=no
add_label() {
  [[ "$created" == yes ]] || gh label create "$label" --repo "$repo" --color D93F0B --force \
    --description "A newer open PR duplicates this one: held from merge and review until the owner closes one" >/dev/null 2>&1 || true
  created=yes
  gh api -X POST "repos/$repo/issues/$1/labels" -f "labels[]=$label" >/dev/null 2>&1
}
remove_label() {
  local err
  err=$(gh api -X DELETE "repos/$repo/issues/$1/labels/$label" 2>&1 >/dev/null) || [[ "$err" == *"HTTP 404"* || "$err" == *"Not Found"* ]]
}

new="" excl="" lines="" released=" " kept=" "
while IFS=$'\t' read -r p key line; do
  [[ -n "$p" ]] || continue
  st=$(awk -F'\t' -v p="$p" -v k="$key" '$1 == p && $2 == k { print ($3 == "carried" ? "labelled" : $3) "\t" $4; exit }' <<<"$old")
  # A new pair of a PR already held keeps its hold (#578: a newer PR joined the chain); one the
  # owner released under another pair is labelled again, and says so.
  waived=""
  [[ -n "$st" ]] || st=$(awk -F'\t' -v p="$p" '$1 == p && ($3 == "labelled" || $3 == "carried") { print "labelled\t" $4; exit }' <<<"$old")
  [[ -n "$st" ]] || waived=$(awk -F'\t' -v p="$p" '$1 == p && $3 == "released" { print $2 }' <<<"$old" | paste -sd' ' -)
  status=${st%%$'\t'*} since=${st#*$'\t'}
  if [[ "$status" == released || "$released" == *" $p "* ]]; then
    new+="$p"$'\t'"$key"$'\t'released$'\t'"${since:-$nowts}"$'\t'"$line"$'\n'; continue
  fi
  if [[ "$status" == labelled ]] && ! has_label "$p"; then
    echo "released $p label removed by the owner; merges and reviews resume"
    released+="$p "
    new+="$p"$'\t'"$key"$'\t'released$'\t'"$since"$'\t'"$line"$'\n'; continue
  fi
  if [[ "$status" != labelled && "$dry" == no ]]; then
    if add_label "$p"; then status=labelled; else echo "warn: could not label PR $p $label; excluded this pass, retried next pass"; fi
    # A failed write keeps the owner's release records for this PR, so the pass that labels it says so (#596).
    [[ -z "$waived" || "$status" == labelled || "$kept" == *" $p "* ]] || { new+=$(awk -F'\t' -v p="$p" '$1 == p && $3 == "released"' <<<"$old")$'\n'; kept+="$p "; }
    [[ -z "$waived" || "$status" != labelled ]] || echo "relabelled $p by $key; the owner released it for $waived: remove the label again to release it"
  fi
  [[ "$status" != labelled ]] || new+="$p"$'\t'"$key"$'\t'labelled$'\t'"${since:-$nowts}"$'\t'"$line"$'\n'
  excl+="$p"$'\n' lines+="$line (held since ${since:-$nowts})"$'\n'
done <<<"$now"

# The PRs a reported pair still holds at the end of the pass (`exclude`): a pair the owner waived
# (`released`, this pass or before) holds nothing (#556 review, round 3).
held=" $(awk 'NF' <<<"$excl" | sort -un | paste -sd' ' -) "
# A labelled record whose pair is gone while its PR is still held is carried unread, so the sweep
# settles it with the PR's other records once none holds it (#556 review: a rival that merged
# meanwhile keeps the PR held).
carry=$(awk -F'\t' -v OFS='\t' -v h="$held" 'NR == FNR { k[$1 FS $2] = 1; next }
  ($3 == "labelled" || $3 == "carried") && !(($1 FS $2) in k) && index(h, " " $1 " ") { $3 = "carried"; print }' <(printf '%s\n' "$now") <(printf '%s\n' "$old"))
[[ -z "$carry" ]] || new+=$carry$'\n'
# Sweep: the labelled records whose pair is no longer reported and whose PR nothing holds. The
# owner's release this pass drops them instead: the PR is neither carried nor settled again.
gone=$(awk -F'\t' -v h="$held" -v r="$released" 'NR == FNR { k[$1 FS $2] = 1; next }
  $1 != "" && ($3 == "labelled" || $3 == "carried") && !(($1 FS $2) in k) && index(h r, " " $1 " ") == 0' <(printf '%s\n' "$now") <(printf '%s\n' "$old"))
# One batched read: "number state labelled" for each such PR and its rivals (#556 review: a rival
# that merged leaves its duplicate held, not released).
states="" st_ok=yes
if [[ -n "$gone" ]]; then
  nums=$(awk -F'\t' '{ print $1; n = split(substr($2, index($2, ":") + 1), m, /[:,]/); for (i = 1; i <= n; i++) print m[i] }' <<<"$gone" | sort -nu)
  q='query($owner: String!, $name: String!) { repository(owner: $owner, name: $name) {'
  for n in $nums; do q+=" p$n: pullRequest(number: $n) { number state labels(first: 100) { nodes { name } } }"; done
  states=$("$here/gh-read.sh" --tries 3 -- api graphql -f query="$q }}" -f owner="${repo%%/*}" -f name="${repo#*/}" \
    --jq ".data.repository[] | \"\(.number) \(.state) \([.labels.nodes[].name] | index(\"$label\") != null)\"" 2>/dev/null) ||
    { st_ok=no; echo "warn: the states of PRs $(paste -sd' ' - <<<"$nums") could not be read; their labels are kept, retried next pass"; }
fi
state_of() { awk -v n="$1" '$1 == n { print $2; exit }' <<<"$states"; }
# Settle each PR once over all of its gone records (#556 review): a record whose rival merged keeps
# the PR held, so another record's rival closing unmerged must not take the label off; the records
# that release it are then dropped silently. The label comes off only when every gone record of the
# PR releases it, with one `released` line per PR.
for p in $(cut -f1 <<<"$gone" | awk 'NF && !seen[$0]++'); do
  recs=$(awk -F'\t' -v p="$p" '$1 == p' <<<"$gone")$'\n'
  if [[ "$st_ok" == no ]]; then new+=$recs; continue; fi
  # The duplicate itself closed or merged: the owner acted; nothing to say, the records go.
  if [[ "$(state_of "$p")" != OPEN ]]; then continue; fi
  hold="" hl="" gk=""
  while IFS=$'\t' read -r _ key _ since line; do
    [[ -n "$key" ]] || continue
    gk+="${gk:+ }$key" merged=""
    for r in $(tr ':,' '  ' <<<"${key#*:}"); do [[ "$r" == "$p" || "$(state_of "$r")" != MERGED ]] || merged=$r; done
    [[ -n "$merged" ]] || continue
    f=""; [[ ! "$line" =~ \ for\ (#[^ ]+)\ — ]] || f=" for ${BASH_REMATCH[1]}"
    line="superseded-candidate: PR #$p duplicates merged PR #$merged$f — close #$p?"
    hold+="$p"$'\t'"$key"$'\t'labelled$'\t'"$since"$'\t'"$line"$'\n' hl+="$line (held since $since)"$'\n'
  done <<<"$recs"
  if [[ -n "$hold" ]]; then
    if ! awk -v n="$p" '$1 == n && $3 == "true" { f = 1 } END { exit !f }' <<<"$states"; then
      echo "released $p label removed by the owner; merges and reviews resume"; continue
    fi
    new+=$hold excl+="$p"$'\n' lines+=$hl
    continue
  fi
  if [[ "$dry" == yes ]] || remove_label "$p"; then
    echo "released $p no longer a duplicate ($gk)"
  else
    echo "warn: could not remove $label from PR $p; retried next pass"
    new+=$recs
  fi
done

if [[ "$dry" == no && "$new" != "$old"$'\n' && -n "$new$old" ]]; then
  printf '%s' "$new" >"$file.tmp.$$" && mv "$file.tmp.$$" "$file"
fi
[[ -n "$excl" ]] || exit 0
sort -un <<<"$excl" | awk 'NF { print "exclude " $0 }'
awk 'NF && !seen[$0]++' <<<"$lines"
exit 10
