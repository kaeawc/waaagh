#!/usr/bin/env bats
# permission-log.sh (#701): the PermissionRequest hook logs each request's shape (program and
# subcommand, never arguments), off by default; report ranks the shapes; suggest prints allow
# rules for the read-only ones as advice. Fixtures only: HOME and the state dir are in the test's
# tmpdir. Run: bats permission-log.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  S=$SCRIPTS/permission-log.sh
  export HOME="$BATS_TEST_TMPDIR/home" ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state" ORCHESTRATE_NOW=1765584000
  unset WAAAGH_PERMISSION_LOG
  mkdir -p "$HOME"
  LOG=$ORCHESTRATE_STATE_DIR/permission-log/requests.tsv
}

# bash_req CMD: a PermissionRequest payload for a Bash call running CMD.
bash_req() { jq -cn --arg c "$1" '{hook_event_name:"PermissionRequest",session_id:"s",cwd:"/w",tool_name:"Bash",tool_input:{command:$c,description:"d"}}'; }

# hook CMD: run the hook, opted in, on a Bash request for CMD; asserts exit 0 and empty stdout.
hook() {
  run env WAAAGH_PERMISSION_LOG=on "$S" hook < <(bash_req "$1")
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

# shape_of CMD: the shape column the hook logs for CMD.
shape_of() {
  rm -f "$LOG"
  hook "$1"
  cut -f3 "$LOG"
}

@test "off by default: the hook writes nothing, prints nothing and exits 0" {
  run "$S" hook < <(bash_req "git status")
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ ! -e "$ORCHESTRATE_STATE_DIR" ]
  run env WAAAGH_PERMISSION_LOG=1 "$S" hook < <(bash_req "git status")
  [ "$status" -eq 0 ]
  [ ! -e "$ORCHESTRATE_STATE_DIR" ]
}

@test "on: one line of ISO time, tool and shape, in the state dir, never the repository" {
  hook "git status --short"
  [ "$(cat "$LOG")" = "$(printf '2025-12-13T00:00:00Z\tBash\tgit status')" ]
  [ -z "$(git -C "$SCRIPTS" status --porcelain --untracked-files=all -- . 2>/dev/null | awk '/requests.tsv/')" ]
}

@test "shapes: program and subcommand only, for each fixture" {
  [ "$(shape_of 'git status')" = "git status" ]
  [ "$(shape_of 'git -C /some/dir -c core.x=y --no-pager log --oneline -5')" = "git log" ]
  [ "$(shape_of 'ls -la /Users/someone/private')" = "ls" ]
  [ "$(shape_of 'FOO=1 BAR=baz cargo test --workspace')" = "cargo test" ]
  [ "$(shape_of 'gh pr view 12 --json title')" = "gh pr view" ]
  [ "$(shape_of 'gh api repos/o/r/pulls -f body=x')" = "gh api" ]
  [ "$(shape_of '/usr/bin/git diff HEAD')" = "git diff" ]
  [ "$(shape_of 'a && b | c; d || e & f')" = "a ; b ; c ; d ; e ; f" ]
  [ "$(shape_of 'make test 2>&1 | tail -n 5')" = "make ; tail" ]
  [ "$(shape_of 'echo "x; y | z" && git show')" = "echo ; git show" ]
  [ "$(shape_of 'cargo +nightly build')" = "cargo ?" ]
  [ "$(shape_of '"git" status')" = "?" ]
  [ "$(shape_of '   ')" = "?" ]
}

@test "no argument, path, value or text leaks, whatever the input" {
  secret=ghp_S3cretT0kenValue
  for cmd in \
    "curl -H 'Authorization: token $secret' https://x" \
    "TOKEN=$secret gh pr list" \
    "TOKEN=\"a $secret\" gh pr list" \
    "TOKEN='a $secret b' git status" \
    "git $secret" \
    "echo \"a; $secret\"" \
    "echo 'a && $secret x'" \
    "printf '%s' a\\; $secret" \
    $'cat <<EOF\nx; '"$secret"$' y\nEOF' \
    "x=\$(echo $secret) && ls" \
    "/home/$secret/bin/tool --flag" \
    "gh pr $secret"; do
    rm -f "$LOG"
    hook "$cmd"
    [ -s "$LOG" ]
    if [[ "$(cat "$LOG")" == *S3cret* ]]; then echo "leaked by: $cmd"; cat "$LOG"; false; fi
  done
}

@test "very long input: bounded, and a token past 64 characters logs as ?" {
  long=$(printf 'x%.0s' {1..5000})
  [ "$(shape_of "$long")" = "?" ]
  many=$(printf 'ls; %.0s' {1..40})
  run shape_of "$many"
  [ "$(awk -F ' ; ' '{ print NF }' <<<"$output")" -eq 16 ]
}

@test "other tools log their name only; a malformed payload or a hostile tool name logs nothing useful" {
  run env WAAAGH_PERMISSION_LOG=on "$S" hook < <(jq -cn '{tool_name:"Read",tool_input:{file_path:"/secret/S3cret"}}')
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  run env WAAAGH_PERMISSION_LOG=on "$S" hook < <(jq -cn '{tool_name:"mcp__srv__do_thing",tool_input:{x:"S3cret"}}')
  run env WAAAGH_PERMISSION_LOG=on "$S" hook < <(jq -cn '{tool_name:"Bad Tool S3cret!",tool_input:{}}')
  run env WAAAGH_PERMISSION_LOG=on "$S" hook <<<"not json S3cret"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ "$(cut -f2- "$LOG")" = "$(printf 'Read\tRead\nmcp__srv__do_thing\tmcp__srv__do_thing\n?\t?')" ]
}

@test "the log rotates past 1 MB and report reads both files" {
  mkdir -p "${LOG%/*}"
  awk 'BEGIN { for (i = 0; i < 40000; i++) printf "2025-12-01T00:00:00Z\tBash\tgit log\n" }' >"$LOG"
  hook "git status"
  [ -s "$LOG.1" ]
  [ "$(cat "$LOG")" = "$(printf '2025-12-13T00:00:00Z\tBash\tgit status')" ]
  run "$S" report
  [ "$status" -eq 0 ]
  [[ "$output" == *"requests=40001 "* ]]
}

@test "report ranks shapes by count, counts each part of a compound, and marks the read-only ones" {
  mkdir -p "${LOG%/*}"
  {
    printf '2025-12-13T00:00:00Z\tBash\tgit status\n%.0s' 1 2 3
    printf '2025-12-13T00:00:00Z\tBash\tpython3 ; ls\n'
    printf '2025-12-13T00:00:00Z\tBash\tls\n'
    printf '2025-12-13T00:00:00Z\tBash\tgit push\n'
    printf '2025-12-13T00:00:00Z\tWebFetch\tWebFetch\n'
  } >"$LOG"
  run "$S" report
  [ "$status" -eq 0 ]
  expected="requests=7 log=$LOG
3	ro	Bash	git status
2	ro	Bash	ls
1	-	WebFetch	WebFetch
1	-	Bash	git push
1	-	Bash	python3"
  [ "$output" = "$expected" ]
  run "$S" report --top 1
  [ "$(wc -l <<<"$output")" -eq 2 ]
}

@test "suggest: read-only shapes only, as advice; never an interpreter, shell, runner, env, xargs, sudo or gh api" {
  mkdir -p "${LOG%/*}"
  for s in "git status" "ls" "ls" "gh pr view" "gh api" "bash" "python3" "node" "env" "xargs" "sudo" "make" "npx" "git push" "rm" "sh"; do
    printf '2025-12-13T00:00:00Z\tBash\t%s\n' "$s"
  done >"$LOG"
  printf '2025-12-13T00:00:00Z\tRead\tRead\n' >>"$LOG"
  run "$S" suggest
  [ "$status" -eq 0 ]
  [[ "$output" == *"Advice only: nothing was written"* ]]
  [[ "$output" == *$'2\tBash(ls:*)'* ]]
  [[ "$output" == *$'1\tBash(git status:*)'* ]]
  [[ "$output" == *$'1\tBash(gh pr view:*)'* ]]
  for bad in "gh api" bash python3 node env xargs sudo make npx "git push" rm sh Read; do
    if [[ "$output" == *"($bad"* || "$output" == *"Read"* ]]; then echo "suggested: $bad"; false; fi
  done
  [ ! -e "$HOME/.claude/settings.json" ]
}

@test "no log yet: report and suggest say so with no rows" {
  run "$S" report
  [ "$status" -eq 0 ]
  [ "$output" = "requests=0 log=$LOG" ]
  run "$S" suggest
  [ "$status" -eq 0 ]
  [ "$(wc -l <<<"$output")" -eq 2 ]
}

@test "usage errors exit 2" {
  run "$S"
  [ "$status" -eq 2 ]
  run "$S" frob
  [ "$status" -eq 2 ]
  run "$S" report --top x
  [ "$status" -eq 2 ]
  run "$S" report --bogus
  [ "$status" -eq 2 ]
  run "$S" suggest extra
  [ "$status" -eq 2 ]
}
