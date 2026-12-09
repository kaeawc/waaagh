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
#           both: neither is known to be the duplicate, so the owner picks. Then one line per pair:
#             superseded-candidate: PR #A duplicates PR #B for #N — close #A?
#             superseded-conflict: PRs #A and #B each say they supersede the other — hold both; close one?
#             (three or more: "PRs #A, #B and #C say they supersede each other in a cycle")
#           The superseding PR (#B) is never touched.
#   Release, on the next pass, with no sticky state beyond the label and its record:
#           - the owner removes the label: `released <n> label removed by the owner` and the PR is
#             merged and reviewed again; the record is kept (`released`) while that same pair is
#             still reported, so the label is not put back; a different pair labels it again.
#           - the pair is no longer reported (the rival closed or merged, a "Supersedes" line was
#             edited): the label is removed and `released <n> no longer a duplicate` printed.
#           Reading whether the owner removed a label costs one more read (the open issues with
#           the label), made only when a labelled PR is still reported; a pass with no duplicates
#           and no records makes the one supersede read and writes nothing.
#   report  local only, no GitHub call: the pair lines of the PRs labelled now (for the tick).
#   --dry-run  label nothing, write no record; print what the pass would exclude.
# Records: <state dir>/superseded, one `pr<TAB>key<TAB>labelled|released<TAB>since<TAB>line` row per
#   PR and pair (key `sup:P:Q` or `conflict:A,B[,...]`). A label write that fails is warned
#   (`warn ...`) and retried next pass; the PR is still excluded this pass.
# Supersede status unknown (the read failed): `unknown: ...`, exit 3, nothing labelled, released
#   or swept. The merge pass then merges nothing, as it does when pr-ready.sh's own PR list or the
#   serial-groups titles are unreadable: a duplicate is not merged on a guess. GraphQL refused
#   (api=rest; `gh pr list` needs it): `unknown: ...`, exit 4, no read; the merge pass goes on with
#   only the labels already on PRs excluding them.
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
  awk -F'\t' '$3 == "labelled" && !seen[$5]++ { print $5 }' "$file" 2>/dev/null || true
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
old=$(cat "$file" 2>/dev/null || true)
nowts=$(orch_iso "$(orch_now)")

# The PRs that carry the label now: read only when a PR labelled on an earlier pass is still reported.
carrying="" lab_ok=yes
still=$(awk -F'\t' 'NR == FNR { k[$1 FS $2] = 1; next } $3 == "labelled" && ($1 FS $2) in k { print $1 }' <(printf '%s\n' "$now") <(printf '%s\n' "$old"))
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

new="" excl="" lines="" released=" "
while IFS=$'\t' read -r p key line; do
  [[ -n "$p" ]] || continue
  st=$(awk -F'\t' -v p="$p" -v k="$key" '$1 == p && $2 == k { print $3 "\t" $4; exit }' <<<"$old")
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
  fi
  [[ "$status" != labelled ]] || new+="$p"$'\t'"$key"$'\t'labelled$'\t'"${since:-$nowts}"$'\t'"$line"$'\n'
  excl+="$p"$'\n' lines+="$line"$'\n'
done <<<"$now"

# Sweep: a record whose pair is no longer reported. The label comes off unless another pair still holds the PR.
while IFS=$'\t' read -r p key status since line; do
  [[ -n "$p" && "$status" == labelled ]] || continue
  if awk -F'\t' -v p="$p" -v k="$key" '$1 == p && $2 == k { f = 1 } END { exit !f }' <<<"$now"; then continue; fi
  if grep -qx "$p" <<<"$excl"; then continue; fi
  if [[ "$dry" == yes ]] || remove_label "$p"; then
    echo "released $p no longer a duplicate (${key})"
  else
    echo "warn: could not remove $label from PR $p; retried next pass"
    new+="$p"$'\t'"$key"$'\t'labelled$'\t'"$since"$'\t'"$line"$'\n'
  fi
done <<<"$old"

if [[ "$dry" == no && "$new" != "$old"$'\n' && -n "$new$old" ]]; then
  printf '%s' "$new" >"$file.tmp.$$" && mv "$file.tmp.$$" "$file"
fi
[[ -n "$excl" ]] || exit 0
sort -un <<<"$excl" | awk 'NF { print "exclude " $0 }'
awk 'NF && !seen[$0]++' <<<"$lines"
exit 10
