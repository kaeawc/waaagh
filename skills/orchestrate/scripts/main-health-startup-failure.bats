#!/usr/bin/env bats
# main-health.sh and workflows that no longer start on push (#618): when every push run of a
# workflow in the window is a startup_failure (its trigger moved, e.g. to workflow_run), those runs
# are no evidence and must not hold the branch red. A startup_failure after a run that did start is
# still red. The runs endpoint (actions/runs, REST) is stubbed with the fields GitHub returns.
# Run: bats main-health-startup-failure.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  FX="$BATS_TEST_TMPDIR/fx"; mkdir -p "$FX" "$BATS_TEST_TMPDIR/bin"
  ST="$BATS_TEST_TMPDIR/state/o__r"
  export FX PATH="$BATS_TEST_TMPDIR/bin:$PATH" ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state"
  cat >"$BATS_TEST_TMPDIR/bin/gh" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  "api repos/o/r/actions/runs?"*) jq '{total_count: length, workflow_runs: .}' "$FX/runs.json" ;;
  *) echo "unexpected gh $*" >&2; exit 1 ;;
esac
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/gh"
}

# One REST run: workflow id conclusion sha created_at
rest_run() {
  jq -cn --arg w "$1" --argjson id "$2" --arg c "$3" --arg h "$4" --arg t "$5" \
    '{name: $w, id: $id, run_attempt: 1, status: "completed", conclusion: $c, head_sha: $h,
      created_at: $t, run_started_at: $t}'
}
runs() { jq -s . >"$FX/runs.json"; }
health() { "$SCRIPTS/main-health.sh" --repo o/r --branch main "$@"; }

@test "a workflow whose every push run is a startup_failure is no evidence: main is green" {
  mkdir -p "$ST"; printf 'red aaaaaaaaa Deploy=startup_failure(1)\n2026-12-09T00:00:00Z\n' >"$ST/MAIN_RED"
  { rest_run Deploy 1 startup_failure aaaaaaaaaaaa 2026-05-03T00:00:00Z
    rest_run Deploy 2 startup_failure bbbbbbbbbbbb 2026-11-21T00:00:00Z
    rest_run Commit 3 success cccccccccccc 2026-12-09T00:00:00Z
    rest_run Fuzz 4 success cccccccccccc 2026-12-09T00:00:00Z; } | runs
  run health
  [ "$status" -eq 0 ]
  [ "$output" = "green ccccccccc Commit@ccccccccc,Fuzz@ccccccccc" ]
  [ ! -f "$ST/MAIN_RED" ]
}

@test "a startup_failure after a run that started is still red" {
  { rest_run Deploy 1 success aaaaaaaaaaaa 2026-12-08T00:00:00Z
    rest_run Deploy 2 startup_failure bbbbbbbbbbbb 2026-12-09T00:00:00Z
    rest_run Commit 3 success bbbbbbbbbbbb 2026-12-09T00:00:00Z; } | runs
  run health
  [ "$status" -eq 1 ]
  [ "$output" = "red bbbbbbbbb Deploy=startup_failure(2)" ]
  [ -f "$ST/MAIN_RED" ]
}

@test "a selected workflow with only startup_failure runs is missing, not red" {
  { rest_run Deploy 1 startup_failure aaaaaaaaaaaa 2026-11-21T00:00:00Z
    rest_run Commit 3 success cccccccccccc 2026-12-09T00:00:00Z; } | runs
  run health --workflow Deploy --workflow Commit
  [ "$status" -eq 2 ]
  [ "$output" = "unknown missing=Deploy(startup-failure-only)" ]
}

@test "only startup_failure runs in the window: no completed run" {
  { rest_run Deploy 1 startup_failure aaaaaaaaaaaa 2026-11-21T00:00:00Z; } | runs
  run health
  [ "$status" -eq 2 ]
  [ "$output" = "unknown no completed run" ]
}
