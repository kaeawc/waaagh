#!/usr/bin/env bats
# dev/lane-safety-mutants.sh (#643): mutation testing of lane-safety.sh's decision sites. Run on a
# fixture (a mini hook with two decision sites and a gate that checks only the first), never on the
# real hook: the full run is the nightly workflow's (nightly-verify.yml).
# Run: bats dev-lane-safety-mutants.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  ROOT="$(cd "$SCRIPTS/../../.." && pwd)"
  MUT=$ROOT/dev/lane-safety-mutants.sh
  T=$BATS_TEST_TMPDIR
  mkdir -p "$T/tmp"
  export TMPDIR="$T/tmp"
  # Site main.1 (deny: drop, weaken) and main.2 (ask: drop, negate). `echo "deny $1"` is text in a
  # string, not a call, and the definitions are no sites.
  cat >"$T/hook.sh" <<'EOF'
#!/usr/bin/env bash
deny() { echo "deny $1"; }
ask() { echo "ask $1"; }
case "${1:-}" in
  rm) deny "rm is refused" ;;
  kill) [[ "${2:-}" == -9 ]] || ask "kill without -9" ;;
esac
EOF
  chmod +x "$T/hook.sh"
  # The gate pins only the rm refusal, and logs which file it judged.
  GATE='echo "$LANE_SAFETY" >>"'"$T"'/judged"; [ "$("$LANE_SAFETY" rm)" = "deny rm is refused" ]'
}

@test "the sites are the calls, with drop, weaken and negate where they apply" {
  run "$MUT" --target "$T/hook.sh" --gate true --list
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | cut -f1,2,3 | tr '\t' ' ' | tr '\n' ,)" = "main.1 5 drop,main.1 5 weaken,main.2 6 drop,main.2 6 negate," ]
}

@test "a mutant the gate catches is killed; one it misses survives and is listed" {
  run "$MUT" --target "$T/hook.sh" --gate "$GATE" --out "$T/survivors.tsv"
  [ "$status" -eq 0 ]
  [[ "$output" == *"main.1:drop: killed"* ]]
  [[ "$output" == *"main.1:weaken: killed"* ]]
  [[ "$output" == *"main.2:drop: survived"* ]]
  [[ "$output" == *"main.2:negate: survived"* ]]
  [[ "$output" == *"killed 2, survived 2, timeout 0, invalid 0; score 50%"* ]]
  [ "$(sed -n 1p "$T/survivors.tsv")" = "$(printf 'site\tline\tmutation\tdescription\toutcome')" ]
  [ "$(cut -f1-3 "$T/survivors.tsv" | sed 1d | tr '\t' ' ' | tr '\n' ,)" = "main.2 6 drop,main.2 6 negate," ]
  [[ "$(sed -n 2p "$T/survivors.tsv" | cut -f4)" == 'ask dropped (allow): kill) [[ "${2:-}" == -9 ]] || ask "kill without -9" ;;' ]]
}

@test "the gate judges a copy; the real file is never modified" {
  before=$(cksum <"$T/hook.sh")
  run "$MUT" --target "$T/hook.sh" --gate "$GATE" --out "$T/survivors.tsv"
  [ "$status" -eq 0 ]
  [ "$(cksum <"$T/hook.sh")" = "$before" ]
  [ "$(grep -c . "$T/judged")" -eq 5 ]   # the unmutated baseline and four mutants
  [ "$(grep -cxF "$T/hook.sh" "$T/judged" || true)" -eq 0 ]
}

@test "the temporary directory is removed, after a run and after a harness error" {
  run "$MUT" --target "$T/hook.sh" --gate "$GATE" --out "$T/survivors.tsv"
  [ "$status" -eq 0 ]
  [ -z "$(ls -A "$T/tmp")" ]
  run "$MUT" --target "$T/hook.sh" --gate false
  [ "$status" -eq 2 ]
  [ -z "$(ls -A "$T/tmp")" ]
}

@test "a gate that fails on the unmutated file is a harness error, exit 2" {
  run "$MUT" --target "$T/hook.sh" --gate 'echo gate-broke; exit 1' --out "$T/survivors.tsv"
  [ "$status" -eq 2 ]
  [[ "$output" == *"the gate fails on the unmutated"*"(harness error)"* ]]
  [[ "$output" == *gate-broke* ]]
  [ ! -e "$T/survivors.tsv" ]
}

@test "--sites, --shard and --max pick the mutants that run" {
  run "$MUT" --target "$T/hook.sh" --gate "$GATE" --sites ':negate$'
  [ "$status" -eq 0 ]
  [[ "$output" == *"1 of 1 selected (4 in all)"* ]]
  [[ "$output" == *"main.2:negate: survived"* ]]
  run "$MUT" --target "$T/hook.sh" --gate true --shard 2/2 --list
  [ "$(printf '%s\n' "$output" | cut -f1,3 | tr '\t' ' ' | tr '\n' ,)" = "main.1 weaken,main.2 negate," ]
  run "$MUT" --target "$T/hook.sh" --gate "$GATE" --max 1
  [ "$status" -eq 0 ]
  [[ "$output" == *"1 of 4 selected"*"killed 1, survived 0"* ]]
}

@test "a call with a rule id is a site, and its mutants keep the id (#694)" {
  # Since #694 every decision names its rule: deny ID MSG. A finder that wanted the message first
  # saw no sites in the real hook.
  cat >"$T/idhook.sh" <<'EOF'
#!/usr/bin/env bash
deny() { echo "deny $2 [$1]"; }
ask() { echo "ask $2 [$1]"; }
case "${1:-}" in
  rm) deny ls-rm-x "rm is refused" ;;
  kill) [[ "${2:-}" == -9 ]] || ask ls-kill "kill without -9" ;;
esac
EOF
  run "$MUT" --target "$T/idhook.sh" --gate true --list
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | cut -f1,2,3 | tr '\t' ' ' | tr '\n' ,)" = "main.1 5 drop,main.1 5 weaken,main.2 6 drop,main.2 6 negate," ]
  # The weaken mutant, as the gate sees it: deny became ask, the id is still its first argument.
  run "$MUT" --target "$T/idhook.sh" --gate 'cat "$LANE_SAFETY" >>"'"$T"'/seen"' --sites ':weaken$'
  [ "$status" -eq 0 ]
  [[ "$output" == *"killed 0, survived 1, timeout 0, invalid 0"* ]]
  [ "$(grep -cF 'rm) ask ls-rm-x "rm is refused" ;;' "$T/seen")" -eq 1 ]
}

@test "usage errors exit 2 before any work" {
  run "$MUT" --target "$T/hook.sh"
  [ "$status" -eq 2 ]
  [[ "$output" == *"--target needs --gate"* ]]
  run "$MUT" --target "$T/hook.sh" --gate true --shard 3/2
  [ "$status" -eq 2 ]
  run "$MUT" --target "$T/hook.sh" --gate true --sites '('
  [ "$status" -eq 2 ]
  run "$MUT" --target "$T/nothing.sh" --gate true
  [ "$status" -eq 2 ]
  printf '#!/usr/bin/env bash\necho hi\n' >"$T/plain.sh"
  run "$MUT" --target "$T/plain.sh" --gate true
  [ "$status" -eq 2 ]
  [[ "$output" == *"no decision sites"* ]]
}

@test "the real hook has decision sites in every mutation, and lists without running a gate" {
  run "$MUT" --list --max 400
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | cut -f3 | sort -u | tr '\n' ,)" = "drop,negate,weaken," ]
  [ "$(printf '%s\n' "$output" | grep -c .)" -ge 100 ]
}

@test "a gate that times out is a timeout: listed, not killed, not in the score" {
  command -v timeout >/dev/null 2>&1 || command -v gtimeout >/dev/null 2>&1 || skip "no timeout(1)"
  # Passes the unmutated file and judges the rm refusal as GATE does; sleeps past --timeout on any
  # mutant whose kill line differs from the original.
  slow=$GATE' && { cmp -s "$LANE_SAFETY" "'"$T"'/hook.sh" || sleep 20; }'
  run "$MUT" --target "$T/hook.sh" --gate "$slow" --timeout 1 --sites '^main\.2:' --out "$T/survivors.tsv"
  [ "$status" -eq 0 ]
  [[ "$output" == *"main.2:drop: timeout"* ]]
  [[ "$output" == *"main.2:negate: timeout"* ]]
  [[ "$output" == *"killed 0, survived 0, timeout 2, invalid 0; score n/a"* ]]
  [ "$(cut -f1,3,5 "$T/survivors.tsv" | sed 1d | tr '\t' ' ' | tr '\n' ,)" = "main.2 drop timeout,main.2 negate timeout," ]
}

@test "rows are in --out before the run ends: a run cut off keeps what it found" {
  command -v timeout >/dev/null 2>&1 || skip "no timeout(1)"
  # main.2:drop survives at once; the gate then stalls on main.2:negate (the only mutant with &&).
  stall=$GATE' && { if grep -qF "&& ask" "$LANE_SAFETY"; then sleep 8; fi; }'
  run timeout 5 "$MUT" --target "$T/hook.sh" --gate "$stall" --timeout 60 --out "$T/survivors.tsv"
  [ "$status" -ne 0 ]
  [ "$(cut -f1,3,5 "$T/survivors.tsv" | tr '\t' ' ' | tr '\n' ,)" = "site mutation outcome,main.2 drop survived," ]
}

@test "weaken is not generated for glob_refuse" {
  printf '%s\n' 'glob_refuse() { echo x; }' 'f() {' '  glob_refuse "$1" "why"' '}' >"$T/g.sh"
  run "$MUT" --target "$T/g.sh" --gate true --list
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | cut -f3 | tr '\n' ,)" = "drop," ]
}
