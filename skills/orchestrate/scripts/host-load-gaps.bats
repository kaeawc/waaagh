#!/usr/bin/env bats
# host-load.sh paths host-budget.bats does not reach (#330): what it asks spectra (thresholds,
# root, table size), memory spectra could not read, the memory thresholds set by flag, and a
# spectra that is missing, fails or answers something that is not a load reading. Spectra is the
# test_helper.bash stub. Run: bats scripts/host-load-gaps.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  stub_spectra
  export SPECTRA_STUB_CPUS=4 SPECTRA_STUB_LOAD1=1
  unset ORCHESTRATE_WORKTREE_ROOT
  cd "$BATS_TEST_TMPDIR"   # outside any checkout: no default worktree root
}

row() { printf '%s\n' "$output" | awk -F'\t' -v k="$1" '$1 == k { sub("^[^\t]*\t", ""); print; exit }'; }
calls() { cat "$BATS_TEST_TMPDIR/spectra-calls"; }

@test "spectra is asked for the thresholds, the root and the table size; --top 0 still reads the load" {
  R="$BATS_TEST_TMPDIR/wt"; mkdir -p "$R"
  run "$SCRIPTS/host-load.sh" --worktree-root "$R" --top 3 --load-factor 2 --min-free-gb 6 --backoff-gb 2
  [ "$status" -eq 0 ]
  [ "$(grep '^load ' "$BATS_TEST_TMPDIR/spectra-calls")" = "load --json --top 3 --max-load-per-cpu 2 --min-free-gb 6 --backoff-free-gb 2 --root $(cd "$R" && pwd -P)" ]
  : >"$BATS_TEST_TMPDIR/spectra-calls"
  run "$SCRIPTS/host-load.sh" --top 0
  [ "$status" -eq 0 ]
  [ "$(grep '^load ' "$BATS_TEST_TMPDIR/spectra-calls")" = "load --json --top 1 --max-load-per-cpu 1.5 --min-free-gb 8 --backoff-free-gb 4" ]
  [ "$(printf '%s\n' "$output" | cut -f1 | tr '\n' ' ')" = "verdict load memory device-slots " ]
}

@test "memory thresholds follow the flags; memory spectra could not read holds nothing" {
  SPECTRA_STUB_FREE_GB=7.04 run "$SCRIPTS/host-load.sh" --top 0
  [ "$status" -eq 3 ]
  [ "$(row memory)" = $'7.0\tmin 8, backoff 4' ]
  [ "$(row verdict)" = $'HOLD\tfree memory 7.0 GB < 8 GB' ]
  SPECTRA_STUB_FREE_GB=7.04 run "$SCRIPTS/host-load.sh" --top 0 --min-free-gb 6 --backoff-gb 2 --third-slot-gb 7
  [ "$status" -eq 0 ]
  [ "$(row memory)" = $'7.0\tmin 6, backoff 2' ]
  [ "$(row device-slots)" = 3 ]
  SPECTRA_STUB_FREE_GB=7.04 run "$SCRIPTS/host-load.sh" --top 0 --backoff-gb 7.5
  [ "$status" -eq 4 ]
  [[ "$(row verdict)" == BACKOFF* ]]
  SPECTRA_STUB_FREE_GB=null run "$SCRIPTS/host-load.sh" --top 0
  [ "$status" -eq 0 ]
  [ "$(row memory)" = $'unknown\tmin 8, backoff 4' ]
  [ "$(row device-slots)" = 2 ]
  SPECTRA_STUB_FREE_GB=null SPECTRA_STUB_LOAD1=6 run "$SCRIPTS/host-load.sh" --top 0
  [ "$status" -eq 3 ]
  [[ "$(row verdict)" == $'HOLD\t1-min load 6 >= 6.00'* ]]
}

@test "a missing, failing or garbled spectra is exit 5 with the reason, never a verdict" {
  SPECTRA="$BATS_TEST_TMPDIR/none" run "$SCRIPTS/host-load.sh"
  [ "$status" -eq 5 ]
  [[ "$output" == "spectra: not found ($BATS_TEST_TMPDIR/none). waaagh requires it"* ]]
  SPECTRA_STUB_FAIL=1 run "$SCRIPTS/host-load.sh"
  [ "$status" -eq 5 ]
  [[ "$output" == "host-load.sh: spectra load gave no reading: "* ]]
  echo '{"load1": "high", "cpus": 4}' >"$BATS_TEST_TMPDIR/spectra-load.json"
  run "$SCRIPTS/host-load.sh"
  [ "$status" -eq 5 ]
  echo '{"cpus": 0}' >"$BATS_TEST_TMPDIR/spectra-load.json"
  run "$SCRIPTS/host-load.sh"
  [ "$status" -eq 5 ]
  [[ "$output" != *$'verdict\t'* ]]
}

@test "an idle host: cause idle, and no tables when spectra lists no processes" {
  run "$SCRIPTS/host-load.sh"
  [ "$status" -eq 0 ]
  [ "$(row cause)" = $'idle\thost is idle' ]
  [ "$(row hint)" = "nothing leads the CPU table: the load is falling or brief" ]
  [ "$(printf '%s\n' "$output" | grep -c '^top-\|^family' || true)" -eq 0 ]
}

@test "device rows come from spectra's devices block, even with --top 0; none when spectra has none (#334)" {
  run "$SCRIPTS/host-load.sh" --top 0
  [[ "$output" != *devices* ]]
  echo '{"devices": {"simulators": 2, "emulators": 1, "booted": 3, "booted_recently": 2, "boot_window_seconds": 300,
    "by_root": [{"root": "/wt/lane-a", "booted": 1, "booted_recently": 1}], "list": []}}' >"$BATS_TEST_TMPDIR/spectra-load.json"
  run "$SCRIPTS/host-load.sh" --top 0
  [ "$status" -eq 0 ]
  [ "$(row devices)" = $'3\t2\t300' ]
  [ "$(row devices-root)" = $'/wt/lane-a\t1\t1' ]
}

# lag_busy N: a busy-core source that prints N and records its arguments (wait, cpus).
lag_busy() {
  printf '#!/bin/sh\necho "$@" >"%s/busy-args"\necho %s\n' "$BATS_TEST_TMPDIR" "$1" >"$BATS_TEST_TMPDIR/busy"
  chmod +x "$BATS_TEST_TMPDIR/busy"
  export HOST_LOAD_BUSY_CMD="$BATS_TEST_TMPDIR/busy"
}

@test "--lag-admit: a load HOLD with at most 0.6 x CPUs busy is ADMIT lag-admit; more busy, low memory or no flag keep the HOLD (#445)" {
  export SPECTRA_STUB_LOAD1=20   # limit 6.00 on 4 CPUs; 0.6 x 4 = 2.40
  lag_busy 2.4
  run "$SCRIPTS/host-load.sh" --top 0 --lag-admit --recheck-wait 3
  [ "$status" -eq 0 ]
  [ "$(row verdict)" = $'ADMIT\tlag-admit: 1-min load 20 >= 6.00 but 2.4 of 4 cores busy now (max 2.40), free 32.0 GB' ]
  [ "$(row load)" = $'20\t4 CPUs, limit 6.00' ]
  [ "$(cat "$BATS_TEST_TMPDIR/busy-args")" = "3 4" ]
  lag_busy 2.5
  run "$SCRIPTS/host-load.sh" --top 0 --lag-admit
  [ "$status" -eq 3 ]
  [ "$(row verdict)" = $'HOLD\t1-min load 20 >= 6.00 (1.5 x 4 CPUs)' ]
  HOST_LOAD_LAG_MAX_BUSY=0.7 run "$SCRIPTS/host-load.sh" --top 0 --lag-admit
  [ "$status" -eq 0 ]
  lag_busy 0.5
  HOST_LOAD_LAG_ADMIT=1 run "$SCRIPTS/host-load.sh" --top 0
  [ "$status" -eq 0 ]
  # A memory hold is not a load hold: idle cores do not lift it.
  SPECTRA_STUB_FREE_GB=7 run "$SCRIPTS/host-load.sh" --top 0 --lag-admit
  [ "$status" -eq 3 ]
  SPECTRA_STUB_FREE_GB=7 SPECTRA_STUB_LOAD1=1 run "$SCRIPTS/host-load.sh" --top 0 --lag-admit
  [ "$status" -eq 3 ]
  [ "$(row verdict)" = $'HOLD\tfree memory 7.0 GB < 8 GB' ]
  # Without the flag: the HOLD of main, and no measurement at all.
  rm -f "$BATS_TEST_TMPDIR/busy-args"
  run "$SCRIPTS/host-load.sh" --top 0
  [ "$status" -eq 3 ]
  [ ! -e "$BATS_TEST_TMPDIR/busy-args" ]
}

@test "without --lag-admit there is no re-check and no wait, even with a long --recheck-wait" {
  export SPECTRA_STUB_LOAD1=20
  lag_busy 0
  : >"$BATS_TEST_TMPDIR/spectra-calls"
  SECONDS=0
  run "$SCRIPTS/host-load.sh" --top 0 --recheck-wait 5
  [ "$status" -eq 3 ]
  # One load read and no busy measurement: nothing was re-checked. The 5 s wait was not spent
  # either; the bound leaves room for a slow run under bashcov (#501).
  [ "$(grep -c '^load ' "$BATS_TEST_TMPDIR/spectra-calls")" -eq 1 ]
  [ ! -e "$BATS_TEST_TMPDIR/busy-args" ]
  [ "$SECONDS" -lt 4 ]
}

@test "an unreadable busy source keeps the HOLD" {
  export SPECTRA_STUB_LOAD1=20
  printf '#!/bin/sh\nexit 1\n' >"$BATS_TEST_TMPDIR/busy"; chmod +x "$BATS_TEST_TMPDIR/busy"
  HOST_LOAD_BUSY_CMD="$BATS_TEST_TMPDIR/busy" run "$SCRIPTS/host-load.sh" --top 0 --lag-admit
  [ "$status" -eq 3 ]
  run "$SCRIPTS/host-load.sh" --top 0 --recheck-wait x
  [ "$status" -eq 2 ]
}

@test "busy cores from two /proc/stat samples and from top's second CPU usage line" {
  source "$SCRIPTS/_lib.sh"
  # deltas: total 1000, idle 400, iowait 100: 50% busy of 8 CPUs
  run orch_busy_proc_stat 8 "cpu  100 0 100 800 100 0 0 0 0 0" "cpu  350 0 350 1200 200 0 0 0 0 0"
  [ "$output" = "4.00" ]
  run orch_busy_proc_stat 8 "cpu  1 0 1 8 0 0 0 0" "cpu  1 0 1 8 0 0 0 0"
  [ "$status" -ne 0 ]
  top_out=$'Processes: 400 total\nCPU usage: 40.00% user, 30.00% sys, 30.00% idle\nCPU usage: 5.00% user, 5.00% sys, 90.00% idle\n'
  run orch_busy_top 10 <<<"$top_out"
  [ "$output" = "1.00" ]
  run orch_busy_top 10 <<<"no cpu line here"
  [ "$status" -ne 0 ]
}
