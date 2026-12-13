#!/usr/bin/env bats
# engine-route.sh plan (#457): one plan across local lanes, Hive workers and cloud routines, read
# from fixture issue and PR lists (and once from a stubbed gh). Run: bats engine-route.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  FX="$BATS_TEST_TMPDIR/fx"; mkdir -p "$FX" "$BATS_TEST_TMPDIR/bin"
  export FX PATH="$BATS_TEST_TMPDIR/bin:$PATH" ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state"
  export ORCHESTRATE_NOW=1790510400   # 2026-09-27T12:00:00Z
  unset ORCHESTRATE_MERGE_SENSITIVE ORCHESTRATE_VERIFY_ON_MAIN_LABEL
  ST="$ORCHESTRATE_STATE_DIR/o__r"; mkdir -p "$ST"
  echo '[]' >"$FX/prs.json"
  # Any gh call fails these tests unless a test installs its own stub.
  printf '#!/bin/sh\necho "unexpected gh call: $*" >&2\nexit 9\n' >"$BATS_TEST_TMPDIR/bin/gh"
  chmod +x "$BATS_TEST_TMPDIR/bin/gh"
}

# issues N:LABEL[+LABEL][@MILESTONE] ...: write the fixture issue list.
issues() {
  local spec n rest ms labels
  for spec in "$@"; do
    n=${spec%%:*} rest=${spec#*:} ms=""
    [[ "$rest" != *@* ]] || { ms=${rest#*@}; rest=${rest%@*}; }
    labels=$rest
    jq -nc --argjson n "$n" --arg l "$labels" --arg m "$ms" \
      '{number: $n, title: "t\($n)", labels: [$l | split("+")[] | select(length > 0) | {name: .}],
        milestone: (if $m == "" then null else {title: $m} end)}'
  done | jq -sc . >"$FX/issues.json"
}
plan() { "$SCRIPTS/engine-route.sh" plan --repo o/r --issues "$FX/issues.json" --prs "$FX/prs.json" "$@"; }
lane() { printf '%s\twork/%s-x\t%s\t%s\t%s\t%s\n' "$1" "${2%%,*}" "$2" "$3" "$4" "${5:-active}" >>"$ST/lanes.tsv"; }

@test "a needs-local issue is never assigned to Hive or the cloud, even with only those slots free" {
  issues 1:needs-local:ios-simulator 2:needs-local:android-emulator 3:cloud-ready
  run plan --free hive=3,cloud=3
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "hold #1 no free local slot" ]
  [ "${lines[1]}" = "hold #2 no free local slot" ]
  [ "${lines[2]}" = "assign #3 hive cloud-ready" ]
  run plan --free local=1,hive=3,cloud=3
  [ "${lines[0]}" = "assign #1 local needs-local:ios-simulator" ]
  [ "${lines[1]}" = "hold #2 no free local slot" ]
  [[ "$output" != *"#1 hive"* && "$output" != *"#1 cloud"* && "$output" != *"#2 hive"* && "$output" != *"#2 cloud"* ]]
}

@test "a cloud-ready issue goes only to Hive or the cloud, to the engine with more free slots" {
  issues 1:cloud-ready 2:cloud-ready 3:cloud-ready 4:cloud-ready
  run plan --free local=5,hive=1,cloud=2
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "assign #1 cloud cloud-ready, run_once_at 2026-09-27T12:01:00Z" ]
  [ "${lines[1]}" = "assign #2 hive cloud-ready" ]
  [ "${lines[2]}" = "assign #3 cloud cloud-ready, run_once_at 2026-09-27T12:01:20Z" ]
  [ "${lines[3]}" = "hold #4 no free hive or cloud slot" ]
  [[ "$output" != *" local "* ]]
}

@test "an issue claimed by a Hive worker is held for every other engine" {
  issues 1:cloud-ready 2:needs-local:macos-xcode
  lane /wt/h1 1 src/a.ts hive:sess-1
  lane /wt/h2 2 - hive:sess-2
  run plan --free local=3,hive=3,cloud=3
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "hold #1 claimed by hive:sess-1 (lane /wt/h1)" ]
  [ "${lines[1]}" = "hold #2 claimed by hive:sess-2 (lane /wt/h2)" ]
  # An ended claim no longer holds it; a local lane's (agent -) and a cloud row's do.
  : >"$ST/lanes.tsv"
  lane /wt/h1 1 src/a.ts hive:sess-1 merged
  lane /wt/l2 2 - -
  run plan --free local=3,hive=3,cloud=3
  [ "${lines[0]}" = "assign #1 hive cloud-ready" ]
  [ "${lines[1]}" = "hold #2 claimed by local (lane /wt/l2)" ]
}

@test "a live cloud dispatch holds its issue; an expired one does not, and the next run is staggered after it" {
  issues 1:cloud-ready 2:cloud-ready 3:cloud-ready
  printf '1\ttrig_a\t2026-09-27T12:30:00Z\t1\n2\ttrig_b\t2026-09-27T11:00:00Z\t1\n2\t-\t-\t-\texpired\n3\ttrig_c\t2026-09-27T12:00:00Z\t1\trepair\n' >"$ST/cloud-sessions.tsv"
  run plan --free cloud=3
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "hold #1 claimed by cloud:trig_a (dispatched 2026-09-27T12:30:00Z)" ]
  [ "${lines[1]}" = "assign #2 cloud cloud-ready, run_once_at 2026-09-27T12:30:20Z" ]
  [ "${lines[2]}" = "assign #3 cloud cloud-ready, run_once_at 2026-09-27T12:30:40Z" ]
  run plan --free cloud=3 --lead 3600 --stagger 30
  [ "${lines[1]}" = "assign #2 cloud cloud-ready, run_once_at 2026-09-27T13:00:00Z" ]
  [ "${lines[2]}" = "assign #3 cloud cloud-ready, run_once_at 2026-09-27T13:00:30Z" ]
}

@test "a third writer to one registry file is held, counting active lanes and earlier assignments" {
  issues 1:cloud-ready 2:cloud-ready 3:needs-local:ios-simulator 4:cloud-ready
  echo 'gradle/libs.versions.toml' >"$ST/merge-sensitive"
  lane /wt/a 9 gradle/libs.versions.toml,app/x.kt hive:s9
  printf '1\tgradle/libs.versions.toml\n2\tgradle/libs.versions.toml\n3\tgradle/libs.versions.toml\n4\tsrc/b.ts\n' >"$ST/issue-files.tsv"
  run plan --free local=3,hive=3,cloud=3
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "assign #1 hive cloud-ready" ]
  [ "${lines[1]}" = "hold #2 registry gradle/libs.versions.toml already has 2 writers" ]
  [ "${lines[2]}" = "hold #3 registry gradle/libs.versions.toml already has 2 writers" ]
  [ "${lines[3]}" = "assign #4 cloud cloud-ready, run_once_at 2026-09-27T12:01:00Z" ]
  # Globs (where * also matches /) and directory prefixes, from the env too.
  : >"$ST/merge-sensitive"; : >"$ST/lanes.tsv"
  export ORCHESTRATE_MERGE_SENSITIVE='web/budget*.test.ts,contracts/'
  printf '1\tweb/budget/size.test.ts\n2\tweb/budget.test.ts\n3\tweb/budget-x.test.ts\n4\tcontracts/a.json\n' >"$ST/issue-files.tsv"
  lane /wt/c 8 contracts/ - ; lane /wt/d 7 contracts/b.json -
  run plan --free local=3,hive=3,cloud=3
  [ "${lines[0]}" = "assign #1 hive cloud-ready" ]
  [ "${lines[1]}" = "assign #2 cloud cloud-ready, run_once_at 2026-09-27T12:01:00Z" ]
  [ "${lines[2]}" = "hold #3 registry web/budget*.test.ts already has 2 writers" ]
  [ "${lines[3]}" = "hold #4 registry contracts/ already has 2 writers" ]
}

@test "a non-registry file another lane or an earlier assignment owns is held" {
  issues 1:cloud-ready 2:cloud-ready 3:cloud-ready 4:cloud-ready
  lane /wt/a 9 src/ hive:s9
  printf '1\tsrc/a.ts\n2\tdocs/x.md, docs/y.md\n# a comment\n3\tdocs/y.md\n4\tlib/z.sh\n' >"$ST/issue-files.tsv"
  run plan --free hive=3,cloud=3
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "hold #1 file src/a.ts claimed by lane /wt/a (hive:s9)" ]
  [ "${lines[1]}" = "assign #2 hive cloud-ready" ]
  [ "${lines[2]}" = "hold #3 file docs/y.md claimed by #2 in this plan (hive)" ]
  [ "${lines[3]}" = "assign #4 cloud cloud-ready, run_once_at 2026-09-27T12:01:00Z" ]
}

@test "issues outside the current milestone are not assigned when an order is set" {
  issues 1:cloud-ready@M2 2:cloud-ready@M1 3:needs-local:ios-simulator@M1 4:cloud-ready
  printf '# the owner order\nM1\nM2\n' >"$ST/milestone-order"
  run plan --free local=3,hive=3,cloud=3
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "hold #1 outside the current milestone (M1)" ]
  [ "${lines[1]}" = "assign #2 hive cloud-ready" ]
  [ "${lines[2]}" = "assign #3 local needs-local:ios-simulator" ]
  [ "${lines[3]}" = "hold #4 outside the current milestone (M1)" ]
  # M1 done (no open issue left in it): M2 is current. --order replaces the file.
  issues 1:cloud-ready@M2 4:cloud-ready
  run plan --free hive=3
  [ "${lines[0]}" = "assign #1 hive cloud-ready" ]
  [ "${lines[1]}" = "hold #4 outside the current milestone (M2)" ]
  run plan --free hive=3 --order M0
  [ "${lines[0]}" = "hold #1 every milestone in the order is done: ask the owner for the next" ]
  # No order: milestones do not matter.
  rm "$ST/milestone-order"
  run plan --free hive=3
  [ "${lines[1]}" = "assign #4 hive cloud-ready" ]
}

@test "never two engines on one issue: open PRs, routes and the owner's exclusions" {
  issues 1:cloud-ready 2:cloud-ready 3:cloud-ready+needs-local:ios-simulator 4: 5:cloud-ready+needs-human 6:cloud-ready+wontfix 7:cloud-ready+route:parked
  echo 'wontfix' >"$ST/route-exclude"
  jq -n '[{number: 40, title: "Fix thing", body: "Fixes #1", closingIssuesReferences: []},
          {number: 41, title: "x", body: "Part of #2", closingIssuesReferences: [{number: 99}]}]' >"$FX/prs.json"
  run plan --free local=9,hive=9,cloud=9
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "hold #1 in open PR #40" ]
  [ "${lines[1]}" = "hold #2 in open PR #41" ]
  [ "${lines[2]}" = "hold #3 two routes (needs-local:ios-simulator,cloud-ready): issue-route.sh set one" ]
  [ "${lines[3]}" = "hold #4 unrouted: route it first (issue-route.sh)" ]
  [ "${lines[4]}" = "hold #5 not actionable (needs-human)" ]
  [ "${lines[5]}" = "hold #6 not actionable (wontfix)" ]
  [ "${lines[6]}" = "hold #7 not actionable (route:parked)" ]
  [ "${#lines[@]}" -eq 7 ]
}

@test "reads open issues and PRs from GitHub when no lists are given; an unreadable read is exit 5" {
  cat >"$BATS_TEST_TMPDIR/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$FX/calls"
[ "${GH_FAIL:-0}" = 1 ] && { echo "HTTP 404: Not Found" >&2; exit 1; }
case "$1 $2" in
  "issue list") echo '[{"number":5,"title":"a","labels":[{"name":"cloud-ready"}],"milestone":null}]' ;;
  "pr list") echo '[{"number":6,"title":"b","body":"","closingIssuesReferences":[]}]' ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/gh"
  export ORCHESTRATE_GH_API=graphql
  run "$SCRIPTS/engine-route.sh" plan --repo o/r --free cloud=1
  [ "$status" -eq 0 ]
  [ "$output" = "assign #5 cloud cloud-ready, run_once_at 2026-09-27T12:01:00Z" ]
  grep -q 'issue list.*milestone' "$FX/calls"
  GH_FAIL=1 run "$SCRIPTS/engine-route.sh" plan --repo o/r --free cloud=1
  [ "$status" -eq 5 ]
  [[ "$output" == *"open issues could not be read"* ]]
  echo '{"not": "a list"}' >"$FX/bad.json"
  run "$SCRIPTS/engine-route.sh" plan --repo o/r --free cloud=1 --issues "$FX/bad.json" --prs "$FX/prs.json"
  [ "$status" -eq 5 ]
  [[ "$output" == *"not a JSON array"* ]]
}

@test "usage: a command and --free are required, and malformed values are refused before any read" {
  issues 1:cloud-ready
  run "$SCRIPTS/engine-route.sh"
  [ "$status" -eq 2 ]
  run "$SCRIPTS/engine-route.sh" assign
  [ "$status" -eq 2 ]
  run plan
  [ "$status" -eq 2 ]; [[ "$output" == *"needs --free"* ]]
  run plan --free gpu=1
  [ "$status" -eq 2 ]; [[ "$output" == *"not: gpu=1"* ]]
  run plan --free cloud=x
  [ "$status" -eq 2 ]
  run plan --free cloud=1 --stagger soon
  [ "$status" -eq 2 ]; [[ "$output" == *"--stagger must be a whole number"* ]]
  run "$SCRIPTS/engine-route.sh" plan --repo o/r --free cloud=1 --issues "$FX/missing.json"
  [ "$status" -eq 2 ]; [[ "$output" == *"cannot read"* ]]
  run plan --free cloud=1 --bogus
  [ "$status" -eq 2 ]
  run "$SCRIPTS/engine-route.sh" plan -h
  [ "$status" -eq 0 ]; [[ "$output" == *"Engine router"* ]]
}

@test "--free hive=auto takes the Hive count from hive-pool.sh free for this repository (#718)" {
  issues 1:cloud-ready 2:cloud-ready 3:cloud-ready 4:cloud-ready
  POOL="$BATS_TEST_TMPDIR/pool"
  "$SCRIPTS/hive-pool.sh" beat --repo o/r --demand 3 --pool "$POOL" >/dev/null
  "$SCRIPTS/hive-pool.sh" beat --repo o/big --demand 20 --pool "$POOL" >/dev/null
  # Share 3, one already running: 2 free for Hive, the rest overflows to the cloud.
  run plan --free hive=auto,cloud=1 --hive-running o/r=1,o/big=6 --hive-pool "$POOL"
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "assign #1 hive cloud-ready" ]
  [ "${lines[1]}" = "assign #2 hive cloud-ready" ]
  [ "${lines[2]}" = "assign #3 cloud cloud-ready, run_once_at 2026-09-27T12:01:00Z" ]
  [ "${lines[3]}" = "hold #4 no free hive or cloud slot" ]
  # The same from a saved hive_workers answer, with the pool from the environment.
  printf '0 need input · 0 failed · 14 running · 0 idle\n[RUNNING] t — session-1 — o/r@b — just now\n' >"$FX/workers.txt"
  ORCHESTRATE_HIVE_POOL="$POOL" run plan --free hive=auto --hive-workers "$FX/workers.txt"
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "hold #1 no free hive or cloud slot" ]   # the account is full
  # hive=auto needs its input, and the hive flags need hive=auto; a pool error is exit 2.
  run plan --free hive=auto
  [ "$status" -eq 2 ]
  run plan --free hive=2 --hive-running o/r=1
  [ "$status" -eq 2 ]
  mkdir -p "$POOL"; echo x >"$POOL/hive-cap"
  run plan --free hive=auto --hive-running "" --hive-pool "$POOL"
  [ "$status" -eq 2 ]
  [[ "$output" == *"hive-cap"* ]]
}

@test "a numeric --free hive=N is used as given, with no pool read (#718)" {
  issues 1:cloud-ready 2:cloud-ready
  export ORCHESTRATE_HIVE_POOL="$BATS_TEST_TMPDIR/pool"
  mkdir -p "$ORCHESTRATE_HIVE_POOL"; echo 0 >"$ORCHESTRATE_HIVE_POOL/hive-cap"
  run plan --free hive=2
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "assign #1 hive cloud-ready" ]
  [ "${lines[1]}" = "assign #2 hive cloud-ready" ]
  run plan --free hive=auto2
  [ "$status" -eq 2 ]
}

@test "--free naming one engine twice exits 2, hive=auto included (#718 review)" {
  issues 1:cloud-ready
  run plan --free hive=3,hive=auto --hive-running o/a=0
  [ "$status" -eq 2 ]
  [[ "$output" == *"twice"* ]]
  run plan --free local=1,local=2
  [ "$status" -eq 2 ]
}
