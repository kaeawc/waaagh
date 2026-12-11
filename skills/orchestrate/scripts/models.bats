#!/usr/bin/env bats
# models/check-all.sh and models/stale-guard.sh (#487): the model checker as a CI gate and the
# stale-model guard. Temp git repos and a stub checker stand in for TLC; no java is needed.
# Run: bats models.bats

setup() {
  BATS_TEST_TMPDIR=$(cd "$BATS_TEST_TMPDIR" && pwd -P)
  load test_helper
  hermetic_git
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  REPO="$(cd "$SCRIPTS/../../.." && pwd)"
  T=$BATS_TEST_TMPDIR
}

# --- stale-guard -------------------------------------------------------------------------------

# A repo with a covered script, its model dir and an uncovered file, all on main; branch `feat` is
# checked out for the test to change and commit with `change`.
guard_repo() {
  G=$T/g
  mkdir -p "$G/models/lock" "$G/scripts"
  printf 'v1\n' >"$G/scripts/lock.sh"
  printf 'v1\n' >"$G/models/lock/Lock.tla"
  printf 'v1\n' >"$G/README.md"
  printf 'models/lock\tscripts/lock.sh\n' >"$G/models/coverage.tsv"
  git -C "$G" init -q
  git -C "$G" add -A
  git -C "$G" commit -q -m base
  git -C "$G" checkout -q -b feat
}

change() { # change FILE...: edit each file and commit
  local f
  for f in "$@"; do printf 'v2\n' >>"$G/$f"; done
  git -C "$G" add -A
  git -C "$G" commit -q -m change
}

guard() { # guard [extra args]: the guard over main...feat
  run "$REPO/models/stale-guard.sh" --root "$G" --base main --head feat "$@"
}

@test "stale-guard: a covered script changes without its model: fails naming both" {
  guard_repo; change scripts/lock.sh
  guard
  [ "$status" -eq 1 ]
  [[ "$output" == *"stale-model: scripts/lock.sh changed, models/lock/ did not"* ]]
}

@test "stale-guard: the model directory changes too: passes" {
  guard_repo; change scripts/lock.sh models/lock/Lock.tla
  guard
  [ "$status" -eq 0 ]
}

@test "stale-guard: model-unaffected with a reason in the body file: passes" {
  guard_repo; change scripts/lock.sh
  printf 'Fix a typo.\n\nmodel-unaffected: only a comment changed\n' >"$T/body"
  guard --body-file "$T/body"
  [ "$status" -eq 0 ]
  [[ "$output" == *"only a comment changed"* ]]
}

@test "stale-guard: model-unaffected from PR_BODY works too (CRLF body)" {
  guard_repo; change scripts/lock.sh
  PR_BODY=$'text\r\nmodel-unaffected: usage text only\r\n' guard
  [ "$status" -eq 0 ]
}

@test "stale-guard: model-unaffected with an empty reason: fails and says why" {
  guard_repo; change scripts/lock.sh
  printf 'model-unaffected:   \n' >"$T/body"
  guard --body-file "$T/body"
  [ "$status" -eq 1 ]
  [[ "$output" == *"stale-model: scripts/lock.sh"* ]]
  [[ "$output" == *"has no reason"* ]]
}

@test "stale-guard: the marker must start a line" {
  guard_repo; change scripts/lock.sh
  printf 'see model-unaffected: because\n' >"$T/body"
  guard --body-file "$T/body"
  [ "$status" -eq 1 ]
}

@test "stale-guard: the marker may follow whitespace or a list bullet" {
  guard_repo; change scripts/lock.sh
  local line
  for line in '  model-unaffected: usage only' '- model-unaffected: usage only' '* model-unaffected: usage only' $'\t- model-unaffected: usage only'; do
    printf 'text\n%s\n' "$line" >"$T/body"
    guard --body-file "$T/body"
    [ "$status" -eq 0 ]
  done
}

@test "stale-guard: the key is case-sensitive and a quote marker does not count" {
  guard_repo; change scripts/lock.sh
  printf 'Model-Unaffected: usage only\n' >"$T/body"
  guard --body-file "$T/body"
  [ "$status" -eq 1 ]
  printf '> model-unaffected: usage only\n' >"$T/body"
  guard --body-file "$T/body"
  [ "$status" -eq 1 ]
}

@test "stale-guard: the placeholder <reason> and an empty bullet reason fail" {
  guard_repo; change scripts/lock.sh
  printf 'model-unaffected: <reason>\n' >"$T/body"
  guard --body-file "$T/body"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no reason"* ]]
  printf -- '- model-unaffected:  \n' >"$T/body"
  guard --body-file "$T/body"
  [ "$status" -eq 1 ]
  printf 'model-unaffected: <reason>\n- model-unaffected: real one\n' >"$T/body"
  guard --body-file "$T/body"
  [ "$status" -eq 0 ]
  [[ "$output" == *"real one"* ]]
}

@test "stale-guard: a CRLF bullet line works" {
  guard_repo; change scripts/lock.sh
  printf -- '- model-unaffected: usage only\r\n' >"$T/body"
  guard --body-file "$T/body"
  [ "$status" -eq 0 ]
  [[ "$output" != *$'\r'* ]]
}

@test "stale-guard: a path that only contains the model directory is not a model change" {
  guard_repo; mkdir -p "$G/docs/models/lock"; printf 'x\n' >"$G/docs/models/lock/f.md"
  change scripts/lock.sh docs/models/lock/f.md
  guard
  [ "$status" -eq 1 ]
}

@test "stale-guard: no covered script changed: passes" {
  guard_repo; change README.md
  guard
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "stale-guard: a model sibling dir with the same prefix does not count as the model" {
  guard_repo; mkdir -p "$G/models/lock-other"; printf 'x\n' >"$G/models/lock-other/f.tla"
  change scripts/lock.sh models/lock-other/f.tla
  guard
  [ "$status" -eq 1 ]
}

@test "stale-guard: usage errors exit 2" {
  guard_repo
  run "$REPO/models/stale-guard.sh" --root "$G" --base main
  [ "$status" -eq 2 ]
  run "$REPO/models/stale-guard.sh" --root "$G" --base main --head nope-ref
  [ "$status" -eq 2 ]
  run "$REPO/models/stale-guard.sh" --bogus
  [ "$status" -eq 2 ]
}

@test "coverage.tsv: every model directory and covered script exists" {
  local model script n=0
  while IFS=$'\t' read -r model script; do
    [[ -z "$model" || "$model" == \#* ]] && continue
    n=$((n + 1))
    [ -d "$REPO/$model" ]
    [ -f "$REPO/$script" ]
  done <"$REPO/models/coverage.tsv"
  [ "$n" -ge 3 ]
}

# --- check-all ---------------------------------------------------------------------------------

# A models/ tree with two cfgs, a table for both, and a stub checker: exit code from the first line
# of the cfg file (the cfg's text is the code the stub returns; `sleep` makes it hang); the rest of
# the file is what the stub prints, as TLC would.
all_repo() {
  A=$T/a
  mkdir -p "$A/models/m"
  printf '0\n' >"$A/models/m/Good.cfg"
  printf '1\nError: Invariant MutualExclusion is violated.\n' >"$A/models/m/Bad.cfg"
  printf '# header\nmodels/m/Bad.cfg\tviolation\tci\tMutualExclusion\t5\tfinds it\nmodels/m/Good.cfg\tpass\tci\t-\t5\tholds\n' >"$A/models/expected.tsv"
  cat >"$T/stub" <<'STUB'
#!/usr/bin/env bash
code=$(head -n 1 "$1")
if [[ "$code" == sleep ]]; then sleep 30; fi
tail -n +2 "$1"
exit "$code"
STUB
  chmod +x "$T/stub"
  export MODELS_CHECK_CMD=$T/stub
}

all() { run "$REPO/models/check-all.sh" --root "$A" "$@"; }

@test "check-all: every run matches its expectation: passes and prints a summary" {
  all_repo
  all
  [ "$status" -eq 0 ]
  [[ "$output" == *"models/m/Bad.cfg"* && "$output" == *"models/m/Good.cfg"* ]]
  [[ "$output" == *"PASS: 2 run, 2 ok, 0 failed"* ]]
}

@test "check-all: a cfg with no row fails and runs nothing" {
  all_repo; printf '0\n' >"$A/models/m/Extra.cfg"
  all
  [ "$status" -eq 1 ]
  [[ "$output" == *"models/m/Extra.cfg has no row"* ]]
  [[ "$output" != *"PASS"* ]]
}

@test "check-all: a row with no cfg fails" {
  all_repo; printf 'models/m/Gone.cfg\tpass\tci\t-\t5\tx\n' >>"$A/models/expected.tsv"
  all
  [ "$status" -eq 1 ]
  [[ "$output" == *"names models/m/Gone.cfg, which does not exist"* ]]
}

@test "check-all: a repeated or malformed row fails" {
  all_repo; printf 'models/m/Good.cfg\tpass\tci\t-\t5\tagain\n' >>"$A/models/expected.tsv"
  all
  [ "$status" -eq 1 ]
  [[ "$output" == *"two rows"* ]]
  all_repo; printf 'models/m/Good.cfg\tmaybe\tci\t-\n' >"$A/models/expected.tsv"
  all
  [ "$status" -eq 1 ]
  [[ "$output" == *"need path"* ]]
}

@test "check-all: a checker that returns the wrong code is a mismatch" {
  all_repo; printf '1\n' >"$A/models/m/Good.cfg"
  all
  [ "$status" -eq 1 ]
  [[ "$output" == *"expected pass, checker exited 1"* ]]
  [[ "$output" == *"FAIL: 2 run, 1 ok, 1 failed"* ]]
  all_repo; printf '0\n' >"$A/models/m/Bad.cfg"
  all
  [ "$status" -eq 1 ]
  [[ "$output" == *"expected violation, checker exited 0"* ]]
}

@test "check-all: a violation of a different invariant is a mismatch (TypeOK included)" {
  all_repo; printf '1\nError: Invariant NoForeignRelease is violated.\n' >"$A/models/m/Bad.cfg"
  all
  [ "$status" -eq 1 ]
  [[ "$output" == *"expected MutualExclusion to be violated, got: Error: Invariant NoForeignRelease is violated."* ]]
  all_repo; printf '1\nError: Invariant TypeOK is violated.\n' >"$A/models/m/Bad.cfg"
  all
  [ "$status" -eq 1 ]
  [[ "$output" == *"got: Error: Invariant TypeOK is violated."* ]]
  all_repo; printf '1\n' >"$A/models/m/Bad.cfg"
  all
  [ "$status" -eq 1 ]
  [[ "$output" == *"got: no violated line"* ]]
}

@test "check-all: the expected invariant, or a property of that name, is ok; a name that only contains it is not" {
  all_repo; printf '1\nError: Action property MutualExclusion is violated.\n' >"$A/models/m/Bad.cfg"
  all
  [ "$status" -eq 0 ]
  all_repo; printf '1\nError: Invariant MutualExclusionX is violated.\n' >"$A/models/m/Bad.cfg"
  all
  [ "$status" -eq 1 ]
}

@test "check-all: the invariant column: - for pass, a name (not TypeOK) for violation" {
  all_repo; printf 'models/m/Bad.cfg\tviolation\tci\t-\t5\tx\nmodels/m/Good.cfg\tpass\tci\t-\t5\ty\n' >"$A/models/expected.tsv"
  all
  [ "$status" -eq 1 ]
  [[ "$output" == *"the invariant column"* ]]
  all_repo; printf 'models/m/Bad.cfg\tviolation\tci\tTypeOK\t5\tx\nmodels/m/Good.cfg\tpass\tci\t-\t5\ty\n' >"$A/models/expected.tsv"
  all
  [ "$status" -eq 1 ]
  [[ "$output" == *"the invariant column"* ]]
  all_repo; printf 'models/m/Bad.cfg\tviolation\tci\tMutualExclusion\t5\tx\nmodels/m/Good.cfg\tpass\tci\tMutualExclusion\t5\ty\n' >"$A/models/expected.tsv"
  all
  [ "$status" -eq 1 ]
  [[ "$output" == *"the invariant column"* ]]
}

@test "check-all: exit 2 from the checker (TLC could not run) fails even when 2 is not expected" {
  all_repo; printf '2\n' >"$A/models/m/Good.cfg"
  all
  [ "$status" -eq 1 ]
  [[ "$output" == *"TLC could not run"* ]]
}

@test "check-all: a checker over the timeout is killed and fails" {
  all_repo; printf 'sleep\n' >"$A/models/m/Good.cfg"
  local start=$SECONDS
  all --timeout 1
  [ "$status" -eq 1 ]
  [[ "$output" == *"timeout after 1s"* ]]
  [[ "$output" == *"Bad.cfg"* ]]
  [ $((SECONDS - start)) -lt 15 ]
}

@test "check-all: tier ci skips slow rows, tier all runs them" {
  all_repo
  printf 'models/m/Slow.cfg\tviolation\tslow\tMutualExclusion\t5\tlong\n' >>"$A/models/expected.tsv"
  printf '1\nError: Invariant MutualExclusion is violated.\n' >"$A/models/m/Slow.cfg"
  all
  [ "$status" -eq 0 ]
  [[ "$output" != *"Slow.cfg"* ]]
  [[ "$output" == *"2 run"* ]]
  all --tier all
  [ "$status" -eq 0 ]
  [[ "$output" == *"Slow.cfg"* && "$output" == *"3 run"* ]]
}

@test "check-all: usage errors exit 2" {
  all_repo
  all --tier nope
  [ "$status" -eq 2 ]
  all --timeout 0
  [ "$status" -eq 2 ]
  all --bogus
  [ "$status" -eq 2 ]
}

@test "check-all: the seconds column must be a whole number" {
  all_repo; printf 'models/m/Bad.cfg\tviolation\tci\tMutualExclusion\tfast\tx\nmodels/m/Good.cfg\tpass\tci\t-\t5\ty\n' >"$A/models/expected.tsv"
  all
  [ "$status" -eq 1 ]
  [[ "$output" == *"the seconds column"*"models/m/Bad.cfg"* ]]
  all_repo; printf 'models/m/Bad.cfg\tviolation\tci\tMutualExclusion\nmodels/m/Good.cfg\tpass\tci\t-\t5\ty\n' >"$A/models/expected.tsv"
  all
  [ "$status" -eq 1 ]
  [[ "$output" == *"the seconds column"* ]]
}

# all_repo plus a second model directory, n, with one cfg that would fail if it ran.
two_dirs() {
  all_repo
  mkdir -p "$A/models/n"
  printf '1\n' >"$A/models/n/Other.cfg"
  printf 'models/n/Other.cfg\tpass\tci\t-\t5\tfails if run\n' >>"$A/models/expected.tsv"
}

@test "check-all: --dir runs one model directory only, either spelling" {
  two_dirs
  all
  [ "$status" -eq 1 ]
  all --dir m
  [ "$status" -eq 0 ]
  [[ "$output" == *"PASS: 2 run, 2 ok"*"models/m)"* && "$output" != *"Other.cfg"* ]]
  all --dir models/m/
  [ "$status" -eq 0 ]
  all --dir n
  [ "$status" -eq 1 ]
  [[ "$output" == *"Other.cfg"* && "$output" != *"Good.cfg"* ]]
}

@test "check-all: --dir with no rows, or not one directory name, exits 2; the whole table is still checked" {
  two_dirs
  all --dir none
  [ "$status" -eq 2 ]
  [[ "$output" == *"no configuration under models/none/"* ]]
  all --dir ../m
  [ "$status" -eq 2 ]
  printf '0\n' >"$A/models/n/Extra.cfg"
  all --dir m
  [ "$status" -eq 1 ]
  [[ "$output" == *"models/n/Extra.cfg has no row"* ]]
}

@test "check-all: --max-seconds skips the rows measured over it, with a skip line ending in the path" {
  all_repo
  printf '# header\nmodels/m/Bad.cfg\tviolation\tci\tMutualExclusion\t31\tslow one\nmodels/m/Good.cfg\tpass\tci\t-\t30\tholds\n' >"$A/models/expected.tsv"
  printf 'sleep\n' >"$A/models/m/Bad.cfg"
  local start=$SECONDS
  all --max-seconds 30
  [ "$status" -eq 0 ]
  [ $((SECONDS - start)) -lt 15 ]
  [[ "$output" == *"skip"*"31s"*"models/m/Bad.cfg"* ]]
  [[ "$(grep '^skip ' <<<"$output" | awk '{ print $NF }')" == models/m/Bad.cfg ]]
  [[ "$output" == *"PASS: 1 run, 1 ok, 0 failed"*"1 skipped over 30s"* ]]
  all --max-seconds x
  [ "$status" -eq 2 ]
}

@test "expected.tsv: the real table has one row per cfg under models/ and runs clean through a table-driven stub" {
  cat >"$T/stub" <<STUB
#!/usr/bin/env bash
rel=\${1#$REPO/}
want=\$(awk -F'\t' -v p="\$rel" '\$1 == p { print \$2 }' "$REPO/models/expected.tsv")
inv=\$(awk -F'\t' -v p="\$rel" '\$1 == p { print \$4 }' "$REPO/models/expected.tsv")
[[ "\$want" == violation ]] && { echo "Error: Invariant \$inv is violated."; exit 1; }
exit 0
STUB
  chmod +x "$T/stub"
  MODELS_CHECK_CMD=$T/stub run "$REPO/models/check-all.sh" --tier all
  [ "$status" -eq 0 ]
  [[ "$output" == *"PASS:"* ]]
}
