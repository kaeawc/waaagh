#!/usr/bin/env bats
# dev/pre-push.sh and dev/githooks/pre-push (#642): the local pre-push check runs only what the
# pushed range affects, under a total cap. A small repository holds copies of the real scripts, a
# covered script with its model and suites, and a stub model checker; no java is needed.

setup() {
  BATS_TEST_TMPDIR=$(cd "$BATS_TEST_TMPDIR" && pwd -P)
  load test_helper
  hermetic_git
  ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../../.." && pwd)"
  T=$BATS_TEST_TMPDIR
  export WAAAGH_PREPUSH_CACHE=$T/cache ORCHESTRATE_VALIDATE_DIR=$T/validate
  unset WAAAGH_PREPUSH WAAAGH_PREPUSH_CAP WAAAGH_PREPUSH_VALIDATE_CMD TLA2TOOLS
  R=$T/repo
  S=$R/skills/orchestrate/scripts
  mkdir -p "$R/dev/githooks" "$R/models/lock" "$R/models/other" "$S"
  cp "$ROOT/dev/pre-push.sh" "$ROOT/dev/test.sh" "$R/dev/"
  cp "$ROOT/dev/githooks/pre-push" "$R/dev/githooks/"
  cp "$ROOT/models/check-all.sh" "$ROOT/models/stale-guard.sh" "$R/models/"
  local f
  for f in validate.sh fingerprint.sh excerpt.sh _lib.sh test_helper.bash; do cp "$ROOT/skills/orchestrate/scripts/$f" "$S/"; done
  printf 'models/lock\tskills/orchestrate/scripts/lock.sh\nmodels/other\tskills/orchestrate/scripts/other.sh\n' >"$R/models/coverage.tsv"
  printf '0\n' >"$R/models/lock/Lock.cfg"
  printf 'sleep\n' >"$R/models/lock/Lock_long.cfg"
  printf '0\n' >"$R/models/other/Other.cfg"
  {
    printf '# path\texpected\ttier\tinvariant\tseconds\tnote\n'
    printf 'models/lock/Lock.cfg\tpass\tci\t-\t3\tquick\n'
    printf 'models/lock/Lock_long.cfg\tpass\tci\t-\t90\tover 30 s, never run here\n'
    printf 'models/other/Other.cfg\tpass\tci\t-\t3\tanother model\n'
  } >"$R/models/expected.tsv"
  printf '#!/usr/bin/env bash\necho lock v1\n' >"$S/lock.sh"
  printf '#!/usr/bin/env bash\necho other v1\n' >"$S/other.sh"
  printf '@test "lock suite" {\n  true\n}\n' >"$S/lock.bats"
  printf '@test "lock gaps suite" {\n  true\n}\n' >"$S/lock-gaps.bats"
  printf '@test "other suite" {\n  true\n}\n' >"$S/other.bats"
  printf '@test "a suite named for no script" {\n  true\n}\n' >"$S/unrelated.bats"
  chmod +x "$S"/*.sh
  # The stub checker: the cfg's first line is its exit code (`sleep` hangs); it logs each cfg run.
  cat >"$T/stub" <<STUB
#!/usr/bin/env bash
echo "\$1" >>"$T/checked"
code=\$(head -n 1 "\$1")
if [[ "\$code" == sleep ]]; then sleep 60; fi
exit "\$code"
STUB
  chmod +x "$T/stub"
  export MODELS_CHECK_CMD=$T/stub
  # A stub bats for dev/test.sh: a nested real bats run is traced line by line under bashcov and
  # took minutes a test in the coverage job. The suite's one test passes, fails on `false`, or
  # hangs on `sleep`, as the real one would.
  cat >"$T/bats" <<'STUB'
#!/usr/bin/env bash
name=$(sed -n 's/^@test "\(.*\)" {$/\1/p' "$1" | head -n 1)
echo "1..1"
if grep -q sleep "$1"; then sleep 30; fi
if grep -q false "$1"; then echo "not ok 1 $name"; exit 1; fi
echo "ok 1 $name"
STUB
  chmod +x "$T/bats"
  export BATS=$T/bats
  git -C "$R" init -q
  git -C "$R" add -A
  git -C "$R" commit -q -m base
  git init -q --bare "$T/remote.git"
  git -C "$R" remote add origin "$T/remote.git"
  git -C "$R" push -q origin main
  BASE=$(git -C "$R" rev-parse HEAD)
}

commit() { # commit MESSAGE FILE...: append a line to each file and commit
  local msg=$1 f
  shift
  for f in "$@"; do printf '# v2\n' >>"$R/$f"; done
  git -C "$R" add -A
  git -C "$R" commit -q -m "$msg"
}

prepush() { # prepush [REMOTE_SHA]: the hook on a push of HEAD to main
  local head
  head=$(git -C "$R" rev-parse HEAD)
  run bash -c 'cd "$1" && printf "refs/heads/main %s refs/heads/main %s\n" "$2" "$3" | dev/pre-push.sh origin "$4"' _ \
    "$R" "$head" "${1:-$BASE}" "$T/remote.git"
}

@test "a push touching one covered script: shellcheck, its model's quick configs and its suites only" {
  commit $'lock: tweak\n\nmodel-unaffected: only an echo changed' skills/orchestrate/scripts/lock.sh
  prepush
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"shellcheck (1 file(s)): ok"* ]]
  [[ "$output" == *"stale-guard: ok"* ]]
  [[ "$output" == *"models models/lock: ok"* ]]
  [[ "$output" == *"lock-gaps.bats lock.bats"*": ok"* ]]
  [[ "$output" != *"other.bats"* && "$output" != *"unrelated.bats"* ]]
  [[ "$(cat "$T/checked")" == "$R/models/lock/Lock.cfg" ]]
  [[ "$output" == *"deferred to CI:"*"models/lock/Lock_long.cfg (over 30 s)"* ]]
}

@test "the stale-model guard reads the range's commit messages: no model-unaffected line fails the push" {
  commit "lock: tweak" skills/orchestrate/scripts/lock.sh
  prepush
  [ "$status" -eq 1 ]
  [[ "$output" == *"stale-model: skills/orchestrate/scripts/lock.sh changed, models/lock/ did not"* ]]
  [[ "$output" == *"pre-push: FAIL"*"stale-guard"* ]]
  [[ "$output" == *"WAAAGH_PREPUSH=skip"* ]]
}

@test "a failing suite or a failing model fails the push" {
  printf '@test "broken" {\n  false\n}\n' >"$S/lock-gaps.bats"
  commit "lock: tweak, model-unaffected below
model-unaffected: test" skills/orchestrate/scripts/lock.sh
  prepush
  [ "$status" -eq 1 ]
  [[ "$output" == *"not ok 1 broken"* && "$output" == *"FAIL"*"bats"* ]]
  printf '@test "fixed" {\n  true\n}\n' >"$S/lock-gaps.bats"
  printf '1\n' >"$R/models/lock/Lock.cfg"
  git -C "$R" add -A && git -C "$R" commit -q -m "model breaks"
  prepush
  [ "$status" -eq 1 ]
  [[ "$output" == *"models models/lock: FAIL"* ]]
}

@test "a passed tree is cached and skipped; nothing is cached when a step was skipped or deferred" {
  printf '@test "x" {\n  true\n}\n' >"$S/unrelated.bats"
  git -C "$R" add -A && git -C "$R" commit -q -m "suite only"
  prepush
  [ "$status" -eq 0 ]
  [[ "$output" == *"unrelated.bats"*": ok"* && "$output" == *"pre-push: passed"* ]]
  prepush
  [ "$status" -eq 0 ]
  [[ "$output" == *"skip: this tree passed the pre-push check before"* && "$output" != *"bats ("* ]]
  # The model step deferred a config: not cached, so a second run checks again.
  commit $'lock\n\nmodel-unaffected: x' skills/orchestrate/scripts/lock.sh
  prepush
  prepush
  [ "$status" -eq 0 ]
  [[ "$output" != *"passed the pre-push check before"* ]]
}

@test "no tla2tools.jar and no MODELS_CHECK_CMD: the models step prints skipped" {
  unset MODELS_CHECK_CMD
  commit $'lock\n\nmodel-unaffected: x' skills/orchestrate/scripts/lock.sh
  TLA2TOOLS=$T/none.jar prepush
  [ "$status" -eq 0 ]
  [[ "$output" == *"models (models/lock): skipped (no tla2tools.jar"* ]]
  [[ "$output" == *"skipped: models"* ]]
  [ ! -e "$T/checked" ]
}

@test "a changed model file checks its model; an uncovered file runs nothing" {
  commit "model only" models/lock/Lock.cfg
  prepush
  [ "$status" -eq 0 ]
  [[ "$output" == *"models models/lock: ok"* && "$output" == *"bats: no suite affected"* ]]
  commit "readme" models/coverage.tsv
  prepush "$(git -C "$R" rev-parse HEAD~1)"
  [ "$status" -eq 0 ]
  [[ "$output" == *"models: none affected"* && "$output" == *"shellcheck: no shell file changed"* ]]
}

@test "over the cap the push passes and lists what was deferred to CI" {
  printf '@test "slow" {\n  sleep 30\n}\n' >"$S/lock-gaps.bats"
  commit $'lock\n\nmodel-unaffected: x' skills/orchestrate/scripts/lock.sh
  local start=$SECONDS
  WAAAGH_PREPUSH_CAP=4 prepush
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ $((SECONDS - start)) -lt 20 ]
  [[ "$output" == *"deferred to CI:"* ]]
  [[ "$output" == *"bats ("*"stopped at the cap"* || "$output" == *"deferred (cap reached)"* ]]
}

@test "WAAAGH_PREPUSH=skip skips everything; a deleted ref checks nothing" {
  commit "lock: no model line" skills/orchestrate/scripts/lock.sh
  WAAAGH_PREPUSH=skip prepush
  [ "$status" -eq 0 ]
  [[ "$output" == "pre-push: skipped (WAAAGH_PREPUSH=skip)" ]]
  run bash -c 'cd "$1" && printf "(delete) 0000000000000000000000000000000000000000 refs/heads/gone %s\n" "$2" | dev/pre-push.sh origin' _ "$R" "$BASE"
  [ "$status" -eq 0 ]
  [[ "$output" == *"refs/heads/gone deleted; nothing to check"* ]]
}

@test "a pushed commit that is not the clean HEAD is checked in a temporary worktree, removed after" {
  commit $'lock\n\nmodel-unaffected: x' skills/orchestrate/scripts/lock.sh
  local pushed
  pushed=$(git -C "$R" rev-parse HEAD)
  printf '@test "dirty" {\n  false\n}\n' >"$S/lock.bats"   # an uncommitted break in the checkout
  run bash -c 'cd "$1" && printf "refs/heads/main %s refs/heads/main %s\n" "$2" "$3" | dev/pre-push.sh origin' _ "$R" "$pushed" "$BASE"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"checking a temporary worktree"* ]]
  [ "$(git -C "$R" worktree list | wc -l)" -eq 1 ]
}

@test "a new branch is measured from its merge base with the remote's main" {
  git -C "$R" checkout -q -b feat
  commit $'lock\n\nmodel-unaffected: x' skills/orchestrate/scripts/lock.sh
  git -C "$R" fetch -q origin
  local head
  head=$(git -C "$R" rev-parse HEAD)
  run bash -c 'cd "$1" && printf "refs/heads/feat %s refs/heads/feat 0000000000000000000000000000000000000000\n" "$2" | dev/pre-push.sh origin' _ "$R" "$head"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"lock-gaps.bats lock.bats"* && "$output" != *"other.bats"* ]]
}

@test "an independent validate.sh PASS receipt for the clean HEAD skips the check" {
  command -v jq >/dev/null || skip "validate.sh needs jq"
  commit "lock: no model line, would fail the guard" skills/orchestrate/scripts/lock.sh
  run "$S/validate.sh" run --dir "$R" --cmd "true" --runner validator --independent
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  WAAAGH_PREPUSH_VALIDATE_CMD=true prepush
  [ "$status" -eq 0 ]
  [[ "$output" == *"skip: validate.sh has a PASS for this tree"* ]]
}

@test "the hook runs on a real git push once core.hooksPath is dev/githooks" {
  git -C "$R" config core.hooksPath dev/githooks
  commit "lock: no model line" skills/orchestrate/scripts/lock.sh
  run git -C "$R" push -q origin main
  [ "$status" -ne 0 ]
  [[ "$output" == *"stale-model"* ]]
  WAAAGH_PREPUSH=skip run git -C "$R" push -q origin main
  [ "$status" -eq 0 ]
}

@test "-h prints the header; an unknown flag or a bad cap exits 2" {
  run "$ROOT/dev/pre-push.sh" -h
  [ "$status" -eq 0 ]
  [[ "$output" == *"WAAAGH_PREPUSH=skip"* ]]
  run "$ROOT/dev/pre-push.sh" --bogus </dev/null
  [ "$status" -eq 2 ]
  WAAAGH_PREPUSH_CAP=0 run "$R/dev/pre-push.sh" origin </dev/null
  [ "$status" -eq 2 ]
}

@test "a push touching lane-safety.md or its corpus runs the spec lint (#640); a failing lint fails the push" {
  mkdir -p "$R/skills/orchestrate" "$R/testdata/lane-safety"
  printf '# contract\n' >"$R/skills/orchestrate/lane-safety.md"
  printf '# corpus\n' >"$R/testdata/lane-safety/corpus.tsv"
  printf '#!/usr/bin/env bash\necho "spec lint ran"\nexit "$(cat testdata/lane-safety/rc 2>/dev/null || echo 0)"\n' >"$R/dev/lane-safety-spec.sh"
  chmod +x "$R/dev/lane-safety-spec.sh"
  git -C "$R" add -A && git -C "$R" commit -q -m "lint" && git -C "$R" push -q origin main
  BASE=$(git -C "$R" rev-parse HEAD)
  commit "contract: reword" skills/orchestrate/lane-safety.md
  prepush
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"spec lint ran"*"lane-safety spec: ok"* ]]
  [[ "$output" == *"lane-safety corpus: skipped"* ]]
  printf '1\n' >"$R/testdata/lane-safety/rc"
  commit "corpus: a row" testdata/lane-safety/corpus.tsv
  prepush
  [ "$status" -eq 1 ]
  [[ "$output" == *"lane-safety spec: FAIL"* ]]
  # A push touching nothing of lane-safety does not run it.
  rm "$R/testdata/lane-safety/rc"
  git -C "$R" add -A && git -C "$R" commit -q -m "rc gone"
  B2=$(git -C "$R" rev-parse HEAD)
  commit "other: tweak" skills/orchestrate/scripts/other.sh
  prepush "$B2"
  [[ "$output" != *"lane-safety spec"* ]]
}
