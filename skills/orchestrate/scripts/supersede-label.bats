#!/usr/bin/env bats
# supersede-label.sh (#556): the merge pass acts on `supersede-check.sh --open` without closing
# anything: a duplicate PR (both sides of a CONFLICT) is labelled superseded-candidate and printed
# as `exclude <n>` with one line for the owner; the owner removing the label, or the rival closing
# without merging, releases it; a rival that merged keeps it held. The real supersede-check.sh runs;
# gh is stubbed with stub_gh_routes.

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  export ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state" ORCHESTRATE_READ_SLEEP=0 GH_READ_FAKE_SLEEP=1 ORCHESTRATE_GH_API=graphql
  export ORCHESTRATE_NOW=1790510400 SINCE=2026-09-27T12:00:00Z
  stub_gh_routes
  REC="$ORCHESTRATE_STATE_DIR/o__r/superseded"
  : >"$FX/empty"; echo '{}' >"$FX/ok.json"
  gh_route 'label create superseded-candidate --repo o/r *' empty
  gh_route 'api -X POST repos/o/r/issues/*/labels -f labels[]=superseded-candidate' ok.json
}

# opr N BODY ISSUE...: one open PR on main as `gh pr list --json` gives it.
opr() {
  jq -nc --argjson n "$1" --arg body "$2" '{number: $n, baseRefName: "main", isDraft: false, body: $body,
    closingIssuesReferences: [$ARGS.positional[] | {number: tonumber, repository: {owner: {login: "o"}, name: "r"}}]}' --args "${@:3}"
}
open_prs() { jq -s . >"$FX/open.json"; }
route_open() { gh_route 'pr list --repo o/r --state open --limit 1000 *' open.json; }
labelled() { printf '%s\n' "$@" >"$FX/carrying"; gh_route 'api --paginate repos/o/r/issues?labels=superseded-candidate&state=open&per_page=100 *' carrying; }
# states "N STATE LABELLED"...: the sweep's one batched read, as its --jq prints it.
states() { printf '%s\n' "$@" >"$FX/states"; gh_route 'api graphql *' states; }
sl() { run "$SCRIPTS/supersede-label.sh" "$1" --repo o/r "${@:2}"; }
count() { run grep -c -- "$1" "$FX/calls"; }

@test "no duplicates: one read, nothing written, output and exit unchanged (#556)" {
  { opr 5 "" 7; opr 8 "" 12; } | open_prs; route_open
  sl pass
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ "$(wc -l <"$FX/calls")" -eq 1 ]
  [ ! -e "$REC" ]
}

@test "a duplicate pair: the candidate is labelled and excluded, one line for the owner, the newer PR untouched" {
  { opr 5 "" 7; opr 8 "" 7; opr 9 "" 30; } | open_prs; route_open
  sl pass
  [ "$status" -eq 10 ]
  [ "${lines[0]}" = "exclude 5" ]
  [ "${lines[1]}" = "superseded-candidate: PR #5 duplicates PR #8 for #7 — close #5? (held since $SINCE)" ]
  [ "${#lines[@]}" -eq 2 ]
  count 'api -X POST repos/o/r/issues/5/labels'
  [ "$output" = 1 ]
  count 'issues/8'
  [ "$output" = 0 ]
  count 'pr close'
  [ "$output" = 0 ]
  [ "$(cut -f1-3 "$REC")" = "$(printf '5\tsup:5:8\tlabelled')" ]
  sl report
  [ "$output" = "superseded-candidate: PR #5 duplicates PR #8 for #7 — close #5? (held since $SINCE)" ]
  # Next pass, the label still on: excluded again, not labelled again.
  labelled 5
  sl pass
  [ "$status" -eq 10 ]
  [ "${lines[0]}" = "exclude 5" ]
  count 'api -X POST'
  [ "$output" = 1 ]
}

@test "the owner removes the label: released next pass and not labelled again; the rival closing drops the record" {
  { opr 5 "" 7; opr 8 "" 7; } | open_prs; route_open
  sl pass
  [ "$status" -eq 10 ]
  labelled ""
  sl pass
  [ "$status" -eq 0 ]
  [ "$output" = "released 5 label removed by the owner; merges and reviews resume" ]
  [ "$(cut -f3 "$REC")" = released ]
  sl pass
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  count 'api -X POST'
  [ "$output" = 1 ]
  sl report
  [ -z "$output" ]
  opr 5 "" 7 | open_prs
  sl pass
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ ! -s "$REC" ]
  count 'DELETE'
  [ "$output" = 0 ]
}

@test "the rival closes without merging: the label comes off (a 404 counts as off); a failed removal is retried" {
  { opr 5 "" 7; opr 8 "" 7; } | open_prs; route_open
  sl pass
  opr 5 "" 7 | open_prs
  states "5 OPEN true" "8 CLOSED false"
  gh_routes <<'R'
[[ "$a" == "api -X DELETE repos/o/r/issues/5/labels/superseded-candidate" ]] && { [ -f "$FX/del-fail" ] && { echo "gh: Server Error (HTTP 502)" >&2; exit 1; }; echo "gh: Label does not exist (HTTP 404)" >&2; exit 1; }
R
  touch "$FX/del-fail"
  sl pass
  [ "$status" -eq 0 ]
  [ "$output" = "warn: could not remove superseded-candidate from PR 5; retried next pass" ]
  [ "$(cut -f3 "$REC")" = labelled ]
  rm "$FX/del-fail"
  sl pass
  [ "$status" -eq 0 ]
  [ "$output" = "released 5 no longer a duplicate (sup:5:8)" ]
  [ ! -s "$REC" ]
}

@test "the rival merges: the duplicate stays labelled and excluded, named against the merged PR, until the owner acts (#556 review)" {
  { opr 5 "" 7; opr 8 "" 7; } | open_prs; route_open
  sl pass
  opr 5 "" 7 | open_prs
  states "5 OPEN true" "8 MERGED false"
  sl pass
  [ "$status" -eq 10 ]
  [ "${lines[0]}" = "exclude 5" ]
  [ "${lines[1]}" = "superseded-candidate: PR #5 duplicates merged PR #8 for #7 — close #5? (held since $SINCE)" ]
  [ "${#lines[@]}" -eq 2 ]
  count 'DELETE'
  [ "$output" = 0 ]
  count 'api graphql'
  [ "$output" = 1 ]
  [ "$(cut -f1-4 "$REC")" = "$(printf '5\tsup:5:8\tlabelled\t%s' "$SINCE")" ]
  sl report
  [ "$output" = "superseded-candidate: PR #5 duplicates merged PR #8 for #7 — close #5? (held since $SINCE)" ]
  ORCHESTRATE_NOW=1790600000 sl pass
  [ "$status" -eq 10 ]
  [ "${lines[1]}" = "superseded-candidate: PR #5 duplicates merged PR #8 for #7 — close #5? (held since $SINCE)" ]
  # The owner removes the label: released once, the record dropped, nothing written to GitHub.
  states "5 OPEN false" "8 MERGED false"
  sl pass
  [ "$status" -eq 0 ]
  [ "$output" = "released 5 label removed by the owner; merges and reviews resume" ]
  [ ! -s "$REC" ]
  count 'DELETE'
  [ "$output" = 0 ]
}

@test "the owner closes the duplicate: nothing printed, the record dropped, no label write" {
  { opr 5 "" 7; opr 8 "" 7; } | open_prs; route_open
  sl pass
  opr 8 "" 7 | open_prs
  states "5 CLOSED true" "8 OPEN false"
  sl pass
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ ! -s "$REC" ]
  count 'DELETE'
  [ "$output" = 0 ]
}

@test "a CONFLICT whose other member merged keeps the rest held; an unreadable state keeps every label" {
  { opr 6 "Supersedes #7" 20; opr 7 "supersedes #6" 20; } | open_prs; route_open
  sl pass
  opr 6 "" 20 | open_prs
  gh_routes <<'R'
case "$a" in "api graphql "*) echo "gh: Server Error (HTTP 502)" >&2; exit 1 ;; esac
R
  sl pass
  [ "$status" -eq 0 ]
  [ "$output" = "warn: the states of PRs 6 7 could not be read; their labels are kept, retried next pass" ]
  [ "$(cut -f3 "$REC" | tr '\n' ' ')" = "labelled labelled " ]
  states "6 OPEN true" "7 MERGED false"
  sl pass
  [ "$status" -eq 10 ]
  [ "${lines[0]}" = "exclude 6" ]
  [ "${lines[1]}" = "superseded-candidate: PR #6 duplicates merged PR #7 — close #6? (held since $SINCE)" ]
  [ "$(cut -f1 "$REC")" = 6 ]
}

@test "one PR in two pairs: the owner's release through one releases both; a pair gone while another still holds the PR reads nothing" {
  { opr 6 "Supersedes #7"; opr 7 "Supersedes #6"; opr 8 "Supersedes #6"; } | open_prs; route_open
  sl pass
  [ "$status" -eq 10 ]
  [ "${lines[0]}" = "exclude 6" ]
  [ "${lines[1]}" = "exclude 7" ]
  [ "$(cut -f1,2 "$REC" | sort | tr '\t\n' ': ')" = "6:conflict:6,7 6:sup:6:8 7:conflict:6,7 " ]
  # PR 8 closes: sup:6:8 is gone, but conflict:6,7 still holds 6, so no state read and no removal.
  { opr 6 "Supersedes #7"; opr 7 "Supersedes #6"; } | open_prs
  labelled 6 7
  sl pass
  [ "$status" -eq 10 ]
  [ "${lines[0]}" = "exclude 6" ]
  count 'api graphql'
  [ "$output" = 0 ]
  count 'DELETE'
  [ "$output" = 0 ]
  # Both pairs again; the owner removes 6's label: one released line, both of its rows released.
  { opr 6 "Supersedes #7"; opr 7 "Supersedes #6"; opr 8 "Supersedes #6"; } | open_prs
  sl pass
  labelled 7
  sl pass
  [ "$status" -eq 10 ]
  [ "${lines[0]}" = "released 6 label removed by the owner; merges and reviews resume" ]
  [ "${lines[1]}" = "exclude 7" ]
  run grep -c '^released' <<<"$output"
  [ "$output" = 1 ]
  [ "$(awk -F'\t' '$1 == 6 { print $3 }' "$REC" | tr '\n' ' ')" = "released released " ]
}

# two_rivals_go FIRST ROWS: #6 is in sup:6:8 and conflict:6,7; FIRST (`8merges` or `7closes`) goes on
# one pass, the other rival on the next. The gone pair is carried (ROWS: 6's key:status rows), out of
# `report`; #6 must stay held against merged #8 (#556 review, round 2).
two_rivals_go() {
  { opr 6 "Supersedes #7"; opr 7 "Supersedes #6"; opr 8 "Supersedes #6"; } | open_prs; route_open
  sl pass
  [ "$status" -eq 10 ]
  case $1 in 8merges) { opr 6 "Supersedes #7"; opr 7 "Supersedes #6"; } | open_prs; labelled 6 7 ;; 7closes) { opr 6 "Supersedes #7"; opr 8 "Supersedes #6"; } | open_prs; labelled 6 ;; esac
  states "6 OPEN true" "7 CLOSED false" "8 MERGED false"
  sl pass
  [ "$status" -eq 10 ]
  [ "${lines[0]}" = "exclude 6" ]
  [ "$(awk -F'\t' '$1 == 6 { print $2 ":" $3 }' "$REC" | sort | tr '\n' ' ')" = "$2" ]
  run "$SCRIPTS/supersede-label.sh" report --repo o/r
  [ "${#lines[@]}" -eq 1 ]
  # The other rival goes: both of 6's pairs are gone in one pass; one keeps it held, so no DELETE.
  opr 6 "Supersedes #7" | open_prs
  sl pass
  [ "$status" -eq 10 ]
  [ "$output" = "exclude 6"$'\n'"superseded-candidate: PR #6 duplicates merged PR #8 — close #6? (held since $SINCE)" ]
  count 'DELETE'
  [ "$output" = 0 ]
  [ "$(cut -f1-3 "$REC" | tr '\t\n' ': ')" = "6:sup:6:8:labelled " ]
  # Next pass: still labelled, so still held, not "released by the owner".
  sl pass
  [ "$status" -eq 10 ]
  [ "${lines[0]}" = "exclude 6" ]
  count 'DELETE'
  [ "$output" = 0 ]
  # The owner removes the label: one released line, the record dropped.
  states "6 OPEN false" "8 MERGED false"
  sl pass
  [ "$status" -eq 0 ]
  [ "$output" = "released 6 label removed by the owner; merges and reviews resume" ]
  [ ! -s "$REC" ]
}

@test "one PR in two pairs: #8 merges, then #7 closes unmerged; #6 stays held against merged #8 (#556 review)" {
  two_rivals_go 8merges "conflict:6,7:labelled sup:6:8:carried "
}

@test "one PR in two pairs: #7 closes unmerged, then #8 merges; #6 stays held against merged #8 (#556 review)" {
  two_rivals_go 7closes "conflict:6,7:carried sup:6:8:labelled "
}

@test "a carried pair reported again in the pass the owner removed the label: released, not labelled back (#556 review)" {
  { opr 6 "Supersedes #7"; opr 7 "Supersedes #6"; opr 8 "Supersedes #6"; } | open_prs; route_open
  sl pass
  # #7 closes: conflict:6,7 is carried for #6, which sup:6:8 still holds.
  { opr 6 ""; opr 8 "Supersedes #6"; } | open_prs
  labelled 6
  sl pass
  [ "$status" -eq 10 ]
  [ "$(awk -F'\t' '$1 == 6 { print $2 ":" $3 }' "$REC" | sort | tr '\n' ' ')" = "conflict:6,7:carried sup:6:8:labelled " ]
  count 'api -X POST'
  posts=$output
  # One pass: #7 reopens, #8 closes, and the owner has removed #6's label.
  { opr 6 "Supersedes #7"; opr 7 "Supersedes #6"; } | open_prs
  labelled 7
  states "6 OPEN false" "8 CLOSED false"
  sl pass
  [ "$status" -eq 10 ]
  [ "${lines[0]}" = "released 6 label removed by the owner; merges and reviews resume" ]
  [ "${lines[1]}" = "exclude 7" ]
  [ "$(awk -F'\t' '$1 == 6 { print $2 ":" $3 }' "$REC")" = "conflict:6,7:released" ]
  count 'api -X POST'
  [ "$output" = "$posts" ]
}

@test "a carried pair reported again while the PR's only other pair goes: still labelled, so still held (#556 review)" {
  { opr 6 ""; opr 8 "Supersedes #6"; opr 9 "Supersedes #6"; } | open_prs; route_open
  sl pass
  [ "$status" -eq 10 ]
  { opr 6 ""; opr 9 "Supersedes #6"; } | open_prs
  labelled 6
  sl pass
  [ "$(cut -f2,3 "$REC" | sort | tr '\t\n' ': ')" = "sup:6:8:carried sup:6:9:labelled " ]
  { opr 6 ""; opr 8 "Supersedes #6"; } | open_prs
  sl pass
  [ "$status" -eq 10 ]
  [ "$output" = "exclude 6"$'\n'"superseded-candidate: PR #6 duplicates PR #8 — close #6? (held since $SINCE)" ]
  [ "$(cut -f2,3 "$REC" | sort | tr '\t\n' ': ')" = "sup:6:8:labelled sup:6:9:carried " ]
  # sup:6:9 joined while sup:6:8 held #6: it kept that hold, so one label write in all (#578).
  count 'api -X POST'
  [ "$output" = 1 ]
}

@test "the owner removes the label in a pass where another of the PR's pairs is gone: its records drop, nothing read (#556 review)" {
  { opr 6 "Supersedes #7"; opr 7 "Supersedes #6"; opr 8 "Supersedes #6"; } | open_prs; route_open
  sl pass
  { opr 6 "Supersedes #7"; opr 7 "Supersedes #6"; } | open_prs
  labelled 7
  states "6 OPEN false" "8 MERGED false"
  sl pass
  [ "$status" -eq 10 ]
  [ "${lines[0]}" = "released 6 label removed by the owner; merges and reviews resume" ]
  [ "${lines[1]}" = "exclude 7" ]
  run grep -c '^released' <<<"$output"
  [ "$output" = 1 ]
  [ "$(awk -F'\t' '$1 == 6 { print $2 ":" $3 }' "$REC")" = "conflict:6,7:released" ]
  count 'api graphql'
  [ "$output" = 0 ]
}

@test "a pair the owner waived holds nothing: a later pair whose rival closes unmerged is settled and the label removed (#556 review)" {
  { opr 6 ""; opr 8 "Supersedes #6"; } | open_prs; route_open
  sl pass
  labelled
  sl pass
  [ "$output" = "released 6 label removed by the owner; merges and reviews resume" ]
  # A new pair labels #6 again while sup:6:8 stays waived.
  { opr 6 "Supersedes #7"; opr 7 "Supersedes #6"; opr 8 "Supersedes #6"; } | open_prs
  labelled 6
  sl pass
  [ "$status" -eq 10 ]
  # #7 closes unmerged: conflict:6,7 is settled at once, not carried behind the waived pair.
  { opr 6 ""; opr 8 "Supersedes #6"; } | open_prs
  states "6 OPEN true" "7 CLOSED false"
  gh_route 'api -X DELETE repos/o/r/issues/6/labels/superseded-candidate' ok.json
  sl pass
  [ "$status" -eq 0 ]
  [ "$output" = "released 6 no longer a duplicate (conflict:6,7)" ]
  count 'DELETE'
  [ "$output" = 1 ]
  [ "$(cut -f1-3 "$REC" | tr '\t\n' ': ')" = "6:sup:6:8:released " ]
  sl pass
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "one PR in two pairs whose rivals both close unmerged: one DELETE and one released line naming both pairs" {
  { opr 6 "Supersedes #7"; opr 7 "Supersedes #6"; opr 8 "Supersedes #6"; } | open_prs; route_open
  sl pass
  opr 6 "Supersedes #7" | open_prs
  states "6 OPEN true" "7 CLOSED false" "8 CLOSED false"
  gh_route 'api -X DELETE repos/o/r/issues/6/labels/superseded-candidate' ok.json
  sl pass
  [ "$status" -eq 0 ]
  [ "$output" = "released 6 no longer a duplicate (sup:6:8 conflict:6,7)" ]
  count 'DELETE'
  [ "$output" = 1 ]
  [ ! -s "$REC" ]
}

@test "the sweep in --dry-run reports the release and removes nothing" {
  { opr 5 "" 7; opr 8 "" 7; } | open_prs; route_open
  sl pass
  opr 5 "" 7 | open_prs
  states "5 OPEN true" "8 CLOSED false"
  sl pass --dry-run
  [ "$status" -eq 0 ]
  [ "$output" = "released 5 no longer a duplicate (sup:5:8)" ]
  count 'DELETE'
  [ "$output" = 0 ]
  [ "$(cut -f3 "$REC")" = labelled ]
}

@test "CONFLICT: both PRs are held and labelled, the owner picks; a cycle of three too" {
  { opr 6 "Supersedes #7" 20; opr 7 "supersedes #6" 20; } | open_prs; route_open
  sl pass
  [ "$status" -eq 10 ]
  [ "${lines[0]}" = "exclude 6" ]
  [ "${lines[1]}" = "exclude 7" ]
  [ "${lines[2]}" = "superseded-conflict: PRs #6 and #7 each say they supersede the other — hold both; close one? (held since $SINCE)" ]
  [ "${#lines[@]}" -eq 3 ]
  { opr 6 "Supersedes #7" 20; opr 7 "Supersedes #9" 20; opr 9 "Supersedes #6" 20; opr 11 "Supersedes #12"; opr 12 ""; } | open_prs
  labelled 6 7   # still held under a new pair: whether the owner removed the label is read (#578)
  sl pass
  [ "$status" -eq 10 ]
  [ "${lines[0]}" = "exclude 6" ]
  [ "${lines[3]}" = "exclude 12" ]
  [ "${lines[4]}" = "superseded-candidate: PR #12 duplicates PR #11 — close #12? (held since $SINCE)" ]
  [ "${lines[5]}" = "superseded-conflict: PRs #6, #7 and #9 say they supersede each other in a cycle — hold both; close one? (held since $SINCE)" ]
  [ "${#lines[@]}" -eq 6 ]
  # conflict:6,7 is no longer reported while the cycle still holds 6 and 7: carried, not settled.
  [ "$(cut -f2,3 "$REC" | sort -u | tr '\t\n' ': ')" = "conflict:6,7:carried conflict:6,7,9:labelled sup:12:11:labelled " ]
}

@test "a newer PR joins the chain: the new pair keeps the hold and its since, with no second label write (#578)" {
  { opr 5 "" 7; opr 8 "" 7; } | open_prs; route_open
  sl pass
  [ "$status" -eq 10 ]
  { opr 5 "" 7; opr 8 "" 7; opr 9 "" 7; } | open_prs
  labelled 5
  ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 3600)) sl pass
  [ "$status" -eq 10 ]
  [ "${lines[0]}" = "exclude 5" ]
  [ "${lines[1]}" = "exclude 8" ]
  [ "${lines[2]}" = "superseded-candidate: PR #5 duplicates PR #9 for #7 — close #5? (held since $SINCE)" ]
  [ "${lines[3]}" = "superseded-candidate: PR #8 duplicates PR #9 for #7 — close #8? (held since 2026-09-27T13:00:00Z)" ]
  [ "$(grep -v '^8' "$REC" | cut -f2-4 | sort | tr '\t\n' ': ')" = "sup:5:8:carried:$SINCE sup:5:9:labelled:$SINCE " ]
  count 'api -X POST repos/o/r/issues/5/labels'
  [ "$output" = 1 ]
}

@test "a newer PR joins the chain in the pass the owner removed the label: released, not labelled back (#578)" {
  { opr 5 "" 7; opr 8 "" 7; } | open_prs; route_open
  sl pass
  { opr 5 "" 7; opr 8 "" 7; opr 9 "" 7; } | open_prs
  labelled 8
  sl pass
  [ "${lines[0]}" = "released 5 label removed by the owner; merges and reviews resume" ]
  [ "${lines[1]}" = "exclude 8" ]
  count 'api -X POST repos/o/r/issues/5/labels'
  [ "$output" = 1 ]
  [ "$(awk -F'\t' '$1 == 5 { print $2 ":" $3 }' "$REC")" = "sup:5:9:released" ]
}

@test "the owner released a PR, then a newer PR joins its chain: labelled again with a relabelled line (#578)" {
  { opr 5 "" 7; opr 8 "" 7; } | open_prs; route_open
  sl pass
  labelled ""
  sl pass
  [ "$output" = "released 5 label removed by the owner; merges and reviews resume" ]
  { opr 5 "" 7; opr 8 "" 7; opr 9 "" 7; } | open_prs
  sl pass --dry-run
  [ "$status" -eq 10 ]
  run grep -c '^relabelled' <<<"$output"
  [ "$output" = 0 ]
  sl pass
  [ "$status" -eq 10 ]
  [ "${lines[0]}" = "relabelled 5 by sup:5:9; the owner released it for sup:5:8: remove the label again to release it" ]
  [ "${lines[1]}" = "exclude 5" ]
  [ "$(awk -F'\t' '$1 == 5 { print $2 ":" $3 }' "$REC")" = "sup:5:9:labelled" ]
  count 'api -X POST repos/o/r/issues/5/labels'
  [ "$output" = 2 ]
}

@test "a released PR whose relabel write fails gets a warn line and no relabelled line, and is labelled next pass (#578 review)" {
  { opr 5 "" 7; opr 8 "" 7; } | open_prs; route_open
  sl pass
  labelled ""
  sl pass
  [ "$output" = "released 5 label removed by the owner; merges and reviews resume" ]
  { opr 5 "" 7; opr 8 "" 7; opr 9 "" 7; } | open_prs
  sed -i.bak '/POST/d' "$FX/routes.tsv"
  sl pass
  [ "$status" -eq 10 ]
  [ "${lines[0]}" = "warn: could not label PR 5 superseded-candidate; excluded this pass, retried next pass" ]
  [ "${lines[2]}" = "exclude 5" ]
  run grep -c '^relabelled' <<<"$output"
  [ "$output" = 0 ]
  [ "$(awk -F'\t' '$1 == 5 && $3 == "labelled"' "$REC")" = "" ]
  gh_route 'api -X POST repos/o/r/issues/*/labels -f labels[]=superseded-candidate' ok.json
  sl pass
  [ "$status" -eq 10 ]
  # The next pass labels it (and, since #596, says the owner had released it).
  [ "$(awk -F'\t' '$1 == 5 { print $2 ":" $3 }' "$REC")" = "sup:5:9:labelled" ]
}

@test "a failed relabel keeps the owner's release record: the next successful relabel still prints the relabelled line (#596)" {
  { opr 5 "" 7; opr 8 "" 7; } | open_prs; route_open
  sl pass
  labelled ""
  sl pass
  [ "$output" = "released 5 label removed by the owner; merges and reviews resume" ]
  { opr 5 "" 7; opr 8 "" 7; opr 9 "" 7; } | open_prs
  sed -i.bak '/POST/d' "$FX/routes.tsv"
  sl pass
  [ "${lines[0]}" = "warn: could not label PR 5 superseded-candidate; excluded this pass, retried next pass" ]
  [ "$(awk -F'\t' '$1 == 5 { print $2 ":" $3 }' "$REC")" = "sup:5:8:released" ]
  sl pass
  [ "${lines[0]}" = "warn: could not label PR 5 superseded-candidate; excluded this pass, retried next pass" ]
  [ "$(awk -F'\t' '$1 == 5' "$REC" | wc -l | tr -d ' ')" = 1 ]
  gh_route 'api -X POST repos/o/r/issues/*/labels -f labels[]=superseded-candidate' ok.json
  sl pass
  [ "$status" -eq 10 ]
  [ "${lines[0]}" = "relabelled 5 by sup:5:9; the owner released it for sup:5:8: remove the label again to release it" ]
  [ "$(awk -F'\t' '$1 == 5 { print $2 ":" $3 }' "$REC")" = "sup:5:9:labelled" ]
}

@test "a successful relabel consumes the owner's release record: the old pair's row is gone and no second relabelled line follows (#596)" {
  { opr 5 "" 7; opr 8 "" 7; } | open_prs; route_open
  sl pass
  labelled ""
  sl pass
  { opr 5 "" 7; opr 8 "" 7; opr 9 "" 7; } | open_prs
  sl pass
  [ "${lines[0]}" = "relabelled 5 by sup:5:9; the owner released it for sup:5:8: remove the label again to release it" ]
  [ "$(awk -F'\t' '$1 == 5 { print $2 ":" $3 }' "$REC")" = "sup:5:9:labelled" ]
  labelled 5
  sl pass
  run grep -c '^relabelled' <<<"$output"
  [ "$output" = 0 ]
}

@test "a pass waits for the record lock: one held past the wait is exit 3, nothing changed (#578)" {
  { opr 5 "" 7; opr 8 "" 7; } | open_prs; route_open
  mkdir -p "$ORCHESTRATE_STATE_DIR/o__r"
  exec 7>>"$REC.lock"
  perl -MFcntl=:flock -e 'open(my $f, ">&=", 7) or exit 2; flock($f, LOCK_EX|LOCK_NB) or exit 1'
  SUPERSEDE_LABEL_LOCK_WAIT=1 sl pass
  exec 7>&-
  [ "$status" -eq 3 ]
  [ "$output" = "unknown: another supersede-label.sh pass holds $REC.lock; nothing changed" ]
  [ ! -e "$REC" ]
  count 'api -X POST'
  [ "$output" = 0 ]
  # Released: the next pass runs.
  sl pass
  [ "$status" -eq 10 ]
  # A lock file that cannot be opened is exit 3 too.
  rm -f "$REC.lock"; mkdir "$REC.lock"
  sl pass
  [ "$status" -eq 3 ]
  [ "$output" = "unknown: cannot open $REC.lock; nothing changed" ]
}

@test "supersede status unknown: exit 3, nothing labelled or released; over REST, exit 4 with no read" {
  { opr 5 "" 7; opr 8 "" 7; } | open_prs; route_open
  sl pass
  printf '%s\n' "$(cat "$REC")" >"$BATS_TEST_TMPDIR/before"
  rm "$FX/routes.tsv"
  : >"$FX/calls"
  sl pass
  [ "$status" -eq 3 ]
  [ "${output%%:*}" = unknown ]
  [ "${output: -15}" = "nothing changed" ]
  [ "$(cat "$REC")" = "$(cat "$BATS_TEST_TMPDIR/before")" ]
  count 'api -X'
  [ "$output" = 0 ]
  : >"$FX/calls"
  ORCHESTRATE_GH_API=rest sl pass
  [ "$status" -eq 4 ]
  [ "$output" = "unknown: supersede-check.sh --open needs GraphQL (api=rest); only existing labels exclude" ]
  [ ! -s "$FX/calls" ]
}

@test "a failed label write or label read still excludes; --dry-run writes nothing" {
  { opr 5 "" 7; opr 8 "" 7; } | open_prs; route_open
  sl pass --dry-run
  [ "$status" -eq 10 ]
  [ "${lines[0]}" = "exclude 5" ]
  [ ! -e "$REC" ]
  count 'api -X POST'
  [ "$output" = 0 ]
  sed -i.bak '/POST/d' "$FX/routes.tsv"
  sl pass
  [ "$status" -eq 10 ]
  [ "${lines[0]}" = "warn: could not label PR 5 superseded-candidate; excluded this pass, retried next pass" ]
  [ "${lines[1]}" = "exclude 5" ]
  [ ! -s "$REC" ]
  gh_route 'api -X POST repos/o/r/issues/*/labels -f labels[]=superseded-candidate' ok.json
  sl pass
  [ "$status" -eq 10 ]
  sl pass
  [ "$status" -eq 10 ]
  [ "${lines[0]}" = "warn: the PRs labelled superseded-candidate could not be read; labelled PRs stay excluded" ]
  [ "${lines[1]}" = "exclude 5" ]
}

@test "usage: a subcommand is required; an unknown flag is exit 2; an invalid ORCHESTRATE_GH_API is exit 2 with no read" {
  run "$SCRIPTS/supersede-label.sh"
  [ "$status" -eq 2 ]
  run "$SCRIPTS/supersede-label.sh" pass --nope
  [ "$status" -eq 2 ]
  ORCHESTRATE_GH_API=bogus sl pass
  [ "$status" -eq 2 ]
  [ ! -s "$FX/calls" ]
}
