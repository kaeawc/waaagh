#!/usr/bin/env bats
# shepherd.sh (#454): one pass over the open PRs of every engine, one action line per PR. pr-ready.sh
# and merge-pass.sh are stubs (ORCHESTRATE_SCRIPTS_DIR); review-ledger.sh is the real one, over a
# seeded reviews.tsv; gh answers the open-PR list, single PR reads and `pr ready`.
# Run: bats shepherd.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  FX="$BATS_TEST_TMPDIR/fx" ST="$BATS_TEST_TMPDIR/stubs"; mkdir -p "$FX" "$ST" "$BATS_TEST_TMPDIR/bin"
  export FX PATH="$BATS_TEST_TMPDIR/bin:$PATH" ORCHESTRATE_SCRIPTS_DIR="$ST" ORCHESTRATE_READ_SLEEP=0
  export ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state" ORCHESTRATE_SHEPHERD_UNKNOWN_SLEEP=0
  export ORCHESTRATE_NOW=1795914000 # 2026-11-29T01:00:00Z
  NOW_ISO=$(TZ=UTC0 date -d @1795914000 +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || TZ=UTC0 date -r 1795914000 +%Y-%m-%dT%H:%M:%SZ)
  STATE="$ORCHESTRATE_STATE_DIR/o__r"; mkdir -p "$STATE"
  : >"$FX/open" ; : >"$FX/rows"
  # pr-ready: rows from $FX/rows (or $FX/rows-pr-<n> for --pr N); exit 3 when $FX/ready-fail exists.
  cat >"$ST/pr-ready.sh" <<'STUB'
#!/bin/sh
echo "pr-ready $*" >>"$FX/calls"
[ ! -f "$FX/ready-fail" ] || { echo "boom" >&2; exit 3; }
n=""; while [ $# -gt 0 ]; do [ "$1" = --pr ] && n=$2; shift; done
if [ -n "$n" ]; then cat "$FX/rows-pr-$n"; else cat "$FX/rows"; fi
STUB
  cat >"$ST/merge-pass.sh" <<'STUB'
#!/bin/sh
echo "merge-pass $*" >>"$FX/calls"; echo "merged 101"; echo "pass merged=1 held=0 ready=1 cap=8 untested=-"
STUB
  chmod +x "$ST"/*.sh
  cat >"$BATS_TEST_TMPDIR/bin/gh" <<'STUB'
#!/usr/bin/env bash
all="$*"; all=${all% --include}
echo "gh $all" >>"$FX/calls"
case "$all" in
  "api --paginate repos/o/r/pulls?state=open&per_page=100 --jq "*) [ ! -f "$FX/open-fail" ] || { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }; cat "$FX/open" ;;
  "api repos/o/r/pulls/"*" --jq "*) n=${all#api repos/o/r/pulls/}; n=${n%% *}; [ -f "$FX/pull-$n" ] || { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }; cat "$FX/pull-$n" ;;
  "pr ready "*) n=${all#pr ready }; n=${n%% *}; [ ! -f "$FX/ready-rc-$n" ] || { echo "GraphQL: refused" >&2; exit 1; } ;;
  "api repos/o/r/issues/"*"/comments"*) echo '[]' ;;
  *) echo "unexpected gh call: $all" >&2; exit 9 ;;
esac
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/gh"
}

# open PR LOGIN REF DRAFT HEAD; row PR VERDICT HEAD DETAIL; ledger ISO PR VERDICT HEAD [SESSION];
# own ISO PR EVENT HEAD NOTE.
open_pr() { printf '%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "$5" >>"$FX/open"; }
row() { printf '%s\t%s\t%s\tMERGEABLE\t5\t%s\n' "$1" "$2" "$3" "$4" >>"$FX/rows"; }
ledger() { printf '%s\t%s\t%s\t%s\t-%s\n' "$1" "$2" "$3" "$4" "${5:+	$5}" >>"$STATE/reviews.tsv"; }
own() { printf '%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "$5" >>"$STATE/shepherd.tsv"; }
# pr: an open, non-draft PR by me on a local branch, with a pr-ready row.
pr() { open_pr "$1" me "lane/$1" false "$3"; row "$1" "$2" "$3" "${4:--}"; }
line() { printf '%s\t%s\t%s\t%s' "$1" "$2" "$3" "$4"; }
pass() { run "$SCRIPTS/shepherd.sh" pass --repo o/r --dry-run "$@"; }

@test "no verdict: review, batched by ORCHESTRATE_SHEPHERD_BATCH" {
  for n in 1 2 3 4 5; do pr "10$n" READY "a10${n}aaa"; done
  ORCHESTRATE_SHEPHERD_BATCH=2 pass
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "$(line review 101 a101aaa batch:1)" ]
  [ "${lines[1]}" = "$(line review 102 a102aaa batch:1)" ]
  [ "${lines[2]}" = "$(line review 103 a103aaa batch:2)" ]
  [ "${lines[4]}" = "$(line review 105 a105aaa batch:3)" ]
  [ "${lines[5]}" = "shepherd prs=5 review=5 re-review=0 hold=0 repair=0 ready=0 merge=0 follow-up=0 wait=0 skip=0" ]
}

@test "a running review waits; one past ORCHESTRATE_SHEPHERD_REVIEW_HOURS is listed again" {
  pr 101 WAIT a101aaa pending:build
  pr 102 READY a102aaa
  own 2026-11-29T00:00:00Z 101 reviewing a101aaa -
  own 2026-11-28T00:00:00Z 102 reviewing a102aaa -
  pass
  [ "${lines[0]}" = "$(line wait 101 a101aaa "review since:2026-11-29T00:00:00Z")" ]
  [ "${lines[1]}" = "$(line review 102 a102aaa batch:1)" ]
}

@test "a red: fix-first row does not end a running review; a hand-reviewed shipped head is not running" {
  pr 101 WAIT a101aaa pending:build
  own 2026-11-29T00:00:00Z 101 reviewing a101aaa -
  printf '2026-11-29T00:01:00Z\t101\tfix-first\ta101aaa\tred: sim: triage classified verdict=test-failure\n' >>"$STATE/reviews.tsv"
  printf '2026-11-29T00:02:00Z\t101\trepaired\ta101aaa\t-\n' >>"$STATE/reviews.tsv"
  pass
  [ "${lines[0]}" = "$(line wait 101 a101aaa "review since:2026-11-29T00:00:00Z")" ]
  printf '2026-11-29T00:03:00Z\t101\tship\ta101aaa\t-\n' >>"$STATE/reviews.tsv"
  pass
  [[ "${lines[0]}" != *"review since:"* ]]
}

@test "a review of an older head does not count as running" {
  pr 101 READY a101bbb
  own 2026-11-29T00:00:00Z 101 reviewing a101aaa -
  pass
  [ "${lines[0]}" = "$(line review 101 a101bbb batch:1)" ]
}

@test "incomplete ship: a new review" {
  pr 101 SKIP a101aaa review:incomplete
  ledger 2026-11-29T00:00:00Z 101 incomplete a101aaa
  pass
  [ "${lines[0]}" = "$(line review 101 a101aaa "incomplete batch:1")" ]
}

@test "fix-first on a Hive PR that is not a draft: hold; once held: repair on its engine" {
  pr 101 SKIP a101aaa hold
  ledger 2026-11-29T00:00:00Z 101 fix-first a101aaa
  own 2026-11-29T00:00:00Z 101 engine - hive
  pass
  [ "${lines[0]}" = "$(line hold 101 a101aaa "draft engine:hive verdict:fix-first")" ]
  : >"$FX/open"; : >"$FX/rows"
  open_pr 101 me lane/101 true a101aaa; row 101 SKIP a101aaa draft
  own 2026-11-29T00:01:00Z 101 draft-hold a101aaa -
  pass
  [ "${lines[0]}" = "$(line repair 101 a101aaa "engine:hive from:a101aaa")" ]
}

@test "fix-first on a local PR: repair at once, no draft hold" {
  pr 101 SKIP a101aaa hold
  ledger 2026-11-29T00:00:00Z 101 fix-first a101aaa
  pass
  [ "${lines[0]}" = "$(line repair 101 a101aaa "engine:local from:a101aaa")" ]
}

@test "a work/<n>-auto head branch is a cloud PR" {
  open_pr 101 me work/12-auto false a101aaa; row 101 SKIP a101aaa hold
  ledger 2026-11-29T00:00:00Z 101 fix-first a101aaa
  pass
  [ "${lines[0]}" = "$(line repair 101 a101aaa "engine:cloud from:a101aaa")" ]
}

@test "one repair at a time: a second fix-first waits behind the first" {
  pr 101 SKIP a101aaa hold
  pr 102 SKIP a102aaa hold
  ledger 2026-11-29T00:00:00Z 101 fix-first a101aaa
  ledger 2026-11-29T00:00:00Z 102 fix-first a102aaa
  pass
  [ "${lines[0]}" = "$(line repair 101 a101aaa "engine:local from:a101aaa")" ]
  [ "${lines[1]}" = "$(line wait 102 a102aaa "repair-queued behind:#101")" ]
  ORCHESTRATE_SHEPHERD_REPAIRS=2 pass
  [ "${lines[1]}" = "$(line repair 102 a102aaa "engine:local from:a102aaa")" ]
}

@test "a fix in flight elsewhere queues a new repair; the fixing PR waits until its head moves" {
  pr 101 SKIP a101aaa hold
  pr 102 SKIP a102aaa hold
  ledger 2026-11-29T00:00:00Z 101 fix-first a101aaa
  ledger 2026-11-29T00:05:00Z 101 fixing a101aaa
  ledger 2026-11-29T00:00:00Z 102 fix-first a102aaa
  pass
  [ "${lines[0]}" = "$(line wait 101 a101aaa "fixing engine:local")" ]
  [ "${lines[1]}" = "$(line wait 102 a102aaa "repair-queued behind:#101")" ]
}

@test "the fix pushed: re-review the delta from the reviewed head" {
  pr 101 SKIP a101bbb hold
  ledger 2026-11-29T00:00:00Z 101 fix-first a101aaa
  ledger 2026-11-29T00:05:00Z 101 fixing a101aaa
  pass
  [ "${lines[0]}" = "$(line re-review 101 a101bbb "from:a101aaa batch:1")" ]
}

@test "a red: fix-first (pr-merge.sh --route-red) is not a review: the fix re-reviews from the ship" {
  pr 101 SKIP a101ccc hold
  ledger 2026-11-29T00:00:00Z 101 ship a101aaa
  printf '2026-11-29T00:02:00Z\t101\tfix-first\ta101bbb\tred: sim: triage classified verdict=test-failure\n' >>"$STATE/reviews.tsv"
  ledger 2026-11-29T00:05:00Z 101 fixing a101bbb
  pass
  [ "${lines[0]}" = "$(line re-review 101 a101ccc "from:a101aaa batch:1")" ]
  # A reviewer's fix-first still counts as the reviewed head.
  printf '2026-11-29T00:06:00Z\t101\tfix-first\ta101bbb\treviewer: two findings\n' >>"$STATE/reviews.tsv"
  ledger 2026-11-29T00:07:00Z 101 fixing a101bbb
  pass
  [ "${lines[0]}" = "$(line re-review 101 a101ccc "from:a101bbb batch:1")" ]
}

@test "a cloud repair in flight waits with its session; once repaired, re-review" {
  open_pr 101 me work/9-auto false a101bbb; row 101 SKIP a101bbb hold
  ledger 2026-11-29T00:00:00Z 101 fix-first a101aaa
  printf '2026-11-29T00:05:00Z\t101\trepairing\ta101aaa\t-\ttrig_1\n' >>"$STATE/reviews.tsv"
  pass
  [ "${lines[0]}" = "$(line wait 101 a101bbb "repair session:trig_1 engine:cloud")" ]
  printf '2026-11-29T00:09:00Z\t101\trepaired\ta101bbb\t-\ttrig_1\n' >>"$STATE/reviews.tsv"
  pass
  [ "${lines[0]}" = "$(line re-review 101 a101bbb "from:a101aaa batch:1")" ]
}

@test "the author pushed after a fix-first: re-review from that verdict's head" {
  pr 101 SKIP a101bbb hold
  ledger 2026-11-29T00:00:00Z 101 fix-first a101aaa
  pass
  [ "${lines[0]}" = "$(line re-review 101 a101bbb "from:a101aaa batch:1")" ]
}

@test "rethink: skip for the owner (held as a draft first when its engine merges on green)" {
  pr 101 SKIP a101aaa hold
  ledger 2026-11-29T00:00:00Z 101 rethink a101aaa
  pass
  [ "${lines[0]}" = "$(line skip 101 a101aaa "rethink (the owner decides)")" ]
  own 2026-11-29T00:00:00Z 101 engine - hive
  pass
  [ "${lines[0]}" = "$(line hold 101 a101aaa "draft engine:hive verdict:rethink")" ]
}

@test "ship: READY merges, WAIT waits, BLOCK and other skips go to their roles, stale re-reviews" {
  pr 101 READY a101aaa
  pr 102 WAIT a102aaa pending:build
  pr 103 BLOCK a103aaa conflict
  pr 104 SKIP a104bbb review:stale
  pr 105 SKIP a105aaa label:hold
  for n in 101 102 103 105; do ledger 2026-11-29T00:00:00Z "$n" ship "a${n}aaa"; done
  ledger 2026-11-29T00:00:00Z 104 ship a104aaa
  pass
  [ "${lines[0]}" = "$(line merge 101 a101aaa -)" ]
  [ "${lines[1]}" = "$(line wait 102 a102aaa "checks pending:build")" ]
  [ "${lines[2]}" = "$(line skip 103 a103aaa "BLOCK conflict")" ]
  [ "${lines[3]}" = "$(line re-review 104 a104bbb "from:a104aaa batch:1")" ]
  [ "${lines[4]}" = "$(line skip 105 a105aaa "SKIP label:hold")" ]
  [ "${lines[5]}" = "shepherd prs=5 review=0 re-review=1 hold=0 repair=0 ready=0 merge=1 follow-up=0 wait=1 skip=2" ]
}

@test "ship on our draft hold: ready; on a moved head: re-review; the author's own draft: skip" {
  open_pr 101 me lane/101 true a101bbb; row 101 SKIP a101bbb draft
  open_pr 102 me lane/102 true a102aaa; row 102 SKIP a102aaa draft
  open_pr 103 me lane/103 true a103aaa; row 103 SKIP a103aaa draft
  own 2026-11-29T00:00:00Z 101 draft-hold a101aaa -
  own 2026-11-29T00:00:00Z 102 draft-hold a102aaa -
  ledger 2026-11-29T00:10:00Z 101 ship a101bbb
  ledger 2026-11-29T00:10:00Z 102 ship a102old
  pass
  [ "${lines[0]}" = "$(line ready 101 a101bbb engine:local)" ]
  [ "${lines[1]}" = "$(line re-review 102 a102aaa "from:a102old batch:1")" ]
  [ "${lines[2]}" = "$(line skip 103 a103aaa draft)" ]
}

@test "a draft marked ready again is the author's own once more" {
  open_pr 101 me lane/101 true a101aaa; row 101 SKIP a101aaa draft
  own 2026-11-29T00:00:00Z 101 draft-hold a101aaa -
  own 2026-11-29T00:20:00Z 101 ready a101aaa -
  ledger 2026-11-29T00:10:00Z 101 ship a101aaa
  pass
  [ "${lines[0]}" = "$(line skip 101 a101aaa draft)" ]
}

@test "a fork PR is skipped" {
  pr 101 SKIP a101aaa fork
  pass
  [ "${lines[0]}" = "$(line skip 101 a101aaa fork)" ]
}

@test "a PR that merged mid-review waits for it; its fix-first becomes a follow-up until followed" {
  own 2026-11-29T00:00:00Z 201 reviewing a201aaa -
  printf 'closed\t2026-11-29T00:30:00Z\n' >"$FX/pull-201"
  pass
  [ "${lines[0]}" = "$(line wait 201 a201aaa "merged-mid-review since:2026-11-29T00:00:00Z")" ]
  ledger 2026-11-29T00:40:00Z 201 fix-first a201aaa
  pass
  [ "${lines[0]}" = "$(line follow-up 201 a201aaa verdict:fix-first)" ]
  [ "${lines[1]}" = "shepherd prs=1 review=0 re-review=0 hold=0 repair=0 ready=0 merge=0 follow-up=1 wait=0 skip=0" ]
  run "$SCRIPTS/shepherd.sh" followed --repo o/r --pr 201 --issue 900
  [ "$status" -eq 0 ]
  pass
  [ "${lines[0]}" = "shepherd prs=0 review=0 re-review=0 hold=0 repair=0 ready=0 merge=0 follow-up=0 wait=0 skip=0" ]
}

@test "closed without merging, ship, or an old verdict: no follow-up and no read for the last two" {
  ledger 2026-11-29T00:00:00Z 201 fix-first a201aaa
  printf 'closed\t\n' >"$FX/pull-201"
  ledger 2026-11-29T00:00:00Z 202 ship a202aaa
  ledger 2026-10-01T00:00:00Z 203 fix-first a203aaa
  pass
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "shepherd prs=0 review=0 re-review=0 hold=0 repair=0 ready=0 merge=0 follow-up=0 wait=0 skip=0" ]
  grep -q "pulls/201" "$FX/calls"
  ! grep -q "pulls/202\|pulls/203" "$FX/calls"
}

@test "a merged PR's state that cannot be read is reported, not guessed" {
  ledger 2026-11-29T00:00:00Z 201 fix-first a201aaa
  pass
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "$(line unknown 201 - "state unreadable")" ]
}

@test "mergeable UNKNOWN after a merge is read once more for that PR" {
  open_pr 101 me lane/101 false a101aaa
  printf '101\tBLOCK\ta101aaa\tUNKNOWN\t5\tmergeable=UNKNOWN\n' >"$FX/rows"
  printf '101\tREADY\ta101aaa\tMERGEABLE\t5\t-\n' >"$FX/rows-pr-101"
  ledger 2026-11-29T00:00:00Z 101 ship a101aaa
  pass
  [ "${lines[0]}" = "$(line merge 101 a101aaa -)" ]
  grep -q "pr-ready --repo o/r --pr 101" "$FX/calls"
}

@test "--author reaches pr-ready.sh and merge-pass.sh" {
  pr 101 READY a101aaa
  ledger 2026-11-29T00:00:00Z 101 ship a101aaa
  run "$SCRIPTS/shepherd.sh" pass --repo o/r --author me --author app/hive
  [ "$status" -eq 0 ]
  grep -q "pr-ready --repo o/r --author me --author app/hive" "$FX/calls"
  grep -q "merge-pass --repo o/r --author me --author app/hive" "$FX/calls"
}

@test "--dry-run writes nothing and marks nothing" {
  pr 101 SKIP a101aaa hold
  ledger 2026-11-29T00:00:00Z 101 fix-first a101aaa
  own 2026-11-29T00:00:00Z 101 engine - hive
  pr 102 READY a102aaa
  ledger 2026-11-29T00:00:00Z 102 ship a102aaa
  before=$(cat "$STATE/shepherd.tsv" "$STATE/reviews.tsv")
  pass
  [ "$status" -eq 0 ]
  [ "$(cat "$STATE/shepherd.tsv" "$STATE/reviews.tsv")" = "$before" ]
  ! grep -q "pr ready\|merge-pass" "$FX/calls"
}

@test "a pass applies holds and readies, records them, and merges through merge-pass.sh" {
  pr 101 SKIP a101aaa hold
  ledger 2026-11-29T00:00:00Z 101 fix-first a101aaa
  own 2026-11-29T00:00:00Z 101 engine - hive
  pr 102 READY a102aaa
  ledger 2026-11-29T00:00:00Z 102 ship a102aaa
  open_pr 103 me lane/103 true a103aaa; row 103 SKIP a103aaa draft
  own 2026-11-29T00:00:00Z 103 draft-hold a103old -
  ledger 2026-11-29T00:10:00Z 103 ship a103aaa
  run "$SCRIPTS/shepherd.sh" pass --repo o/r
  [ "$status" -eq 0 ]
  grep -q "gh pr ready 101 --repo o/r --undo" "$FX/calls"
  grep -q "gh pr ready 103 --repo o/r$" "$FX/calls"
  grep -q "^$NOW_ISO	101	draft-hold	a101aaa	-$" "$STATE/shepherd.tsv"
  grep -q "^$NOW_ISO	103	ready	a103aaa	-$" "$STATE/shepherd.tsv"
  [[ "$output" == *"merge-pass merged 101"* ]]
  [ "${lines[${#lines[@]}-1]}" = "shepherd prs=3 review=0 re-review=0 hold=1 repair=0 ready=1 merge=1 follow-up=0 wait=0 skip=0" ]
}

@test "a failed draft mark is reported and exits 5, with nothing recorded" {
  pr 101 SKIP a101aaa hold
  ledger 2026-11-29T00:00:00Z 101 fix-first a101aaa
  own 2026-11-29T00:00:00Z 101 engine - hive
  touch "$FX/ready-rc-101"
  run "$SCRIPTS/shepherd.sh" pass --repo o/r
  [ "$status" -eq 5 ]
  [[ "$output" == *"failed hold 101: GraphQL: refused"* ]]
  ! grep -q draft-hold "$STATE/shepherd.tsv"
}

@test "reads that fail: open PRs or pr-ready.sh exit 3, the ledger exits 4" {
  touch "$FX/open-fail"
  pass
  [ "$status" -eq 3 ]
  [[ "$output" == *"open PRs could not be read"* ]]
  rm "$FX/open-fail"; touch "$FX/ready-fail"
  pass
  [ "$status" -eq 3 ]
  [[ "$output" == *"pr-ready.sh failed: boom"* ]]
  rm "$FX/ready-fail"
  printf '#!/bin/sh\necho "ledger unreadable" >&2; exit 4\n' >"$ST/review-ledger.sh"; chmod +x "$ST/review-ledger.sh"
  pass
  [ "$status" -eq 4 ]
  [[ "$output" == *"ledger could not be read: ledger unreadable"* ]]
}

@test "reviewing, engine and followed append one row each; bad arguments exit 2 with no write" {
  run "$SCRIPTS/shepherd.sh" reviewing --repo o/r --pr 7 --head abcdef1
  [ "$status" -eq 0 ]
  run "$SCRIPTS/shepherd.sh" engine --repo o/r --pr '#7' --engine hive
  [ "$status" -eq 0 ]
  [ "$(cat "$STATE/shepherd.tsv")" = "$NOW_ISO	7	reviewing	abcdef1	-
$NOW_ISO	7	engine	-	hive" ]
  for args in "reviewing --pr 7" "reviewing --pr 7 --head xyz" "engine --pr 7 --engine mars" \
    "followed --pr 7" "pass --pr 7" "engine --pr 7 --engine hive --dry-run" "reviewing --pr 7 --head abcdef1 --author me" "bogus"; do
    # shellcheck disable=SC2086
    run "$SCRIPTS/shepherd.sh" $args --repo o/r
    [ "$status" -eq 2 ] || { echo "$args -> $status"; false; }
  done
  [ "$(wc -l <"$STATE/shepherd.tsv")" -eq 2 ]
  ! grep -q "^gh" "$FX/calls" 2>/dev/null
}

@test "an unknown ledger state is skipped by name" {
  pr 101 SKIP a101aaa hold
  ledger 2026-11-29T00:00:00Z 101 weird a101aaa
  pass
  [ "${lines[0]}" = "$(line skip 101 a101aaa ledger:weird)" ]
}
