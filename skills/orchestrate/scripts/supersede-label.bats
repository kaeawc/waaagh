#!/usr/bin/env bats
# supersede-label.sh (#556): the merge pass acts on `supersede-check.sh --open` without closing
# anything: a duplicate PR (both sides of a CONFLICT) is labelled superseded-candidate and printed
# as `exclude <n>` with one line for the owner; the owner removing the label, or the pair going
# away, releases it. The real supersede-check.sh runs; gh is stubbed with stub_gh_routes.

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  export ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state" ORCHESTRATE_READ_SLEEP=0 GH_READ_FAKE_SLEEP=1 ORCHESTRATE_GH_API=graphql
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
  [ "${lines[1]}" = "superseded-candidate: PR #5 duplicates PR #8 for #7 — close #5?" ]
  [ "${#lines[@]}" -eq 2 ]
  count 'api -X POST repos/o/r/issues/5/labels'
  [ "$output" = 1 ]
  count 'issues/8'
  [ "$output" = 0 ]
  count 'pr close'
  [ "$output" = 0 ]
  [ "$(cut -f1-3 "$REC")" = "$(printf '5\tsup:5:8\tlabelled')" ]
  sl report
  [ "$output" = "superseded-candidate: PR #5 duplicates PR #8 for #7 — close #5?" ]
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

@test "the rival closes: the label comes off (a 404 counts as off); a failed removal is retried" {
  { opr 5 "" 7; opr 8 "" 7; } | open_prs; route_open
  sl pass
  opr 5 "" 7 | open_prs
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

@test "CONFLICT: both PRs are held and labelled, the owner picks; a cycle of three too" {
  { opr 6 "Supersedes #7" 20; opr 7 "supersedes #6" 20; } | open_prs; route_open
  sl pass
  [ "$status" -eq 10 ]
  [ "${lines[0]}" = "exclude 6" ]
  [ "${lines[1]}" = "exclude 7" ]
  [ "${lines[2]}" = "superseded-conflict: PRs #6 and #7 each say they supersede the other — hold both; close one?" ]
  [ "${#lines[@]}" -eq 3 ]
  { opr 6 "Supersedes #7" 20; opr 7 "Supersedes #9" 20; opr 9 "Supersedes #6" 20; opr 11 "Supersedes #12"; opr 12 ""; } | open_prs
  sl pass
  [ "$status" -eq 10 ]
  [ "${lines[0]}" = "exclude 6" ]
  [ "${lines[3]}" = "exclude 12" ]
  [ "${lines[4]}" = "superseded-candidate: PR #12 duplicates PR #11 — close #12?" ]
  [ "${lines[5]}" = "superseded-conflict: PRs #6, #7 and #9 say they supersede each other in a cycle — hold both; close one?" ]
  [ "${#lines[@]}" -eq 6 ]
  [ "$(cut -f2 "$REC" | sort -u | tr '\n' ' ')" = "conflict:6,7,9 sup:12:11 " ]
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

@test "usage: a subcommand is required; an unknown flag is exit 2" {
  run "$SCRIPTS/supersede-label.sh"
  [ "$status" -eq 2 ]
  run "$SCRIPTS/supersede-label.sh" pass --nope
  [ "$status" -eq 2 ]
}
