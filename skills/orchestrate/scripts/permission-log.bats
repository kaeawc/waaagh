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
  [ "$(shape_of 'ls && cat | wc; pwd || date & echo')" = "ls ; cat ; wc ; pwd ; date ; echo" ]
  [ "$(shape_of 'a && b | c')" = "? ; ? ; ?" ]
  [ "$(shape_of 'make test 2>&1 | tail -n 5')" = "make ; tail" ]
  [ "$(shape_of 'echo "x; y | z" && git show')" = "echo ; git show" ]
  [ "$(shape_of 'cargo +nightly build')" = "cargo build" ]
  [ "$(shape_of 'if git diff --quiet; then echo x; fi')" = "git diff ; echo" ]
  [ "$(shape_of '(cd sub && make test) 2>&1 | tail -5')" = "cd ; make ; tail" ]
  [ "$(shape_of './scripts/build.sh --all')" = "?" ]
  [ "$(shape_of '"git" status')" = "?" ]
  [ "$(shape_of '   ')" = "?" ]
}

@test "subcommands come from a fixed list per program; global options are skipped with their values" {
  [ "$(shape_of 'git --git-dir secretrepo status')" = "git status" ]
  [ "$(shape_of 'git --work-tree myclientname --namespace ns diff')" = "git diff" ]
  [ "$(shape_of 'git --git-dir=secretrepo -p log')" = "git log" ]
  [ "$(shape_of 'git --super-prefix sp/ show')" = "git show" ]
  [ "$(shape_of 'git abcdef0123456789abcd')" = "git ?" ]
  [ "$(shape_of 'git')" = "git" ]
  [ "$(shape_of 'cargo mysecret')" = "cargo ?" ]
  [ "$(shape_of 'cargo -Z unstable-options --config x=y nextest run')" = "cargo nextest" ]
  [ "$(shape_of 'gh pr abcdef0123456789')" = "gh pr ?" ]
  [ "$(shape_of 'gh -R owner/repo pr view 12')" = "gh pr view" ]
  [ "$(shape_of 'gh pr --repo owner/repo checks 12')" = "gh pr checks" ]
  [ "$(shape_of 'gh pr')" = "gh pr" ]
  [ "$(shape_of 'gh browse some/private/path')" = "gh browse" ]
  [ "$(shape_of 'gh frobnicate x')" = "gh ?" ]
  [ "$(shape_of 'kubectl -n prodsecret --context ctx get pods')" = "kubectl get" ]
  [ "$(shape_of 'docker -H tcp://h:1 ps')" = "docker ps" ]
  [ "$(shape_of 'jj -R repo --config k=v log')" = "jj log" ]
  [ "$(shape_of 'npm --prefix dir run build')" = "npm run" ]
  [ "$(shape_of 'go vet ./...')" = "go vet" ]
}

@test "every program with subcommands, its value options, and every gh group" {
  while IFS='|' read -r cmd want; do
    [ "$(shape_of "$cmd")" = "$want" ] || { echo "$cmd: $(shape_of "$cmd") != $want"; false; }
  done <<'EOF'
pnpm --filter pkg -C dir run build|pnpm run
yarn --cwd dir add x|yarn add
bun install|bun install
uv --directory d --project p sync|uv sync
aws --profile p --region r s3 ls|aws s3
gcloud --project p --account a projects list|gcloud projects
npm -w ws test|npm test
brew info x|brew info
rustup +stable show|rustup show
pip3 install x|pip3 install
gem list|gem list
bundle exec rake|bundle exec
terraform plan|terraform plan
swift build|swift build
gh issue view 1|gh issue view
gh run list|gh run list
gh workflow run w|gh workflow run
gh repo clone o/r|gh repo clone
gh release list|gh release list
gh search prs q|gh search prs
gh auth status|gh auth status
gh gist list|gh gist list
gh label create x|gh label create
gh cache list|gh cache list
gh secret set NAME|gh secret set
gh variable get NAME|gh variable get
gh project item-list 1|gh project item-list
gh ruleset list|gh ruleset list
gh extension list|gh extension list
gh config get k|gh config get
gh alias list|gh alias list
gh codespace list|gh codespace list
gh attestation verify f|gh attestation verify
gh org list|gh org list
gh ssh-key list|gh ssh-key list
gh gpg-key add f|gh gpg-key add
gh api -X GET x|gh api
echo $HOME; ls|echo ; ls
echo $(f (x); y); pwd|echo ; pwd
EOF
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
    "gh pr $secret" \
    "git --git-dir $secret status" \
    "git --work-tree $secret status" \
    "cargo $secret" \
    "$secret --version"; do
    rm -f "$LOG"
    hook "$cmd"
    [ -s "$LOG" ]
    if [[ "$(cat "$LOG")" == *S3cret* ]]; then echo "leaked by: $cmd"; cat "$LOG"; false; fi
  done
}

@test "the reviewer's leaks: comments, \$(...), backticks, \$'...', <(...) and an unquoted & never reach the log" {
  tok=ghp_$(printf 'A%.0s' {1..36})
  for cmd in \
    "ls # note; $tok" \
    "wget https://h/a?b=1&$tok" \
    "echo \$(a; $tok b)" \
    "echo \$'x\\';$tok y'" \
    $'# fetch PR, then push; this needs auth\ngit push' \
    "echo \`a; $tok\`" \
    "diff <(sort a; $tok) b" \
    "tee >(cat; $tok) </dev/null" \
    "echo \${x:-a;$tok}" \
    "\$(echo git) status; $tok" \
    "ls;#c $tok"$'\n'"$tok"; do
    rm -f "$LOG"
    hook "$cmd"
    [ -s "$LOG" ]
    if [[ "$(cat "$LOG")" == *AAAA* || "$(cat "$LOG")" == *auth* || "$(cat "$LOG")" == *note* ]]; then
      echo "leaked by: $cmd"; cat "$LOG"; false
    fi
  done
  [ "$(shape_of "ls # note; $tok")" = "ls" ]
  [ "$(shape_of $'# fetch PR, then push; this needs auth\ngit push')" = "git push" ]
  [ "$(shape_of "echo \$(a; $tok b)")" = "echo" ]
  [ "$(shape_of "\$(echo git) status")" = "?" ]
  [ "$(shape_of "wget https://h/a?b=1&$tok")" = "wget ; ?" ]
  [ "$(shape_of 'echo a#b; pwd')" = "echo ; pwd" ]
}

@test "the log's shapes only ever hold listed names, ?, spaces and ;" {
  for cmd in "ls -la" "x=1 y" "git --git-dir d status" "gh pr view 1" "curl -s u | jq ." "a b c" "\"q\" r" "cargo +x t" "Xyz_Secret --flag"; do
    hook "$cmd"
  done
  [ -z "$(cut -f3 "$LOG" | LC_ALL=C awk '/[^a-z0-9 ;?.-]/')" ]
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

@test "rotation: a hook that finds the rotate lock taken appends and does not rotate; a stale lock is cleared" {
  mkdir -p "${LOG%/*}/rotate.lock"
  awk 'BEGIN { for (i = 0; i < 40000; i++) printf "2025-12-01T00:00:00Z\tBash\tgit log\n" }' >"$LOG"
  hook "git status"
  [ ! -e "$LOG.1" ]
  [ "$(wc -l <"$LOG")" -eq 40001 ]
  touch -t 202001010000 "${LOG%/*}/rotate.lock"
  hook "git status"
  [ ! -e "${LOG%/*}/rotate.lock" ]
  hook "git status"
  [ "$(wc -l <"$LOG.1")" -eq 40002 ]
  [ "$(wc -l <"$LOG")" -eq 1 ]
}

@test "rotation: hooks racing past 1 MB never move a fresh log over the archived one" {
  mkdir -p "${LOG%/*}"
  awk 'BEGIN { for (i = 0; i < 40000; i++) printf "2025-12-01T00:00:00Z\tBash\tgit log\n" }' >"$LOG"
  req=$BATS_TEST_TMPDIR/req.json
  bash_req "git status" >"$req"
  for _ in 1 2 3 4 5 6 7 8; do
    WAAAGH_PERMISSION_LOG=on "$S" hook <"$req" &
  done
  wait
  [ "$(cat "$LOG.1" "$LOG" | wc -l)" -eq 40008 ]
  [ "$(wc -l <"$LOG.1")" -ge 40000 ]
  [ ! -e "${LOG%/*}/rotate.lock" ]
}

@test "bash 3.2 (/bin/bash on macOS): the hook logs an ISO time and exits 0" {
  [ -x /bin/bash ] || skip "no /bin/bash"
  run env WAAAGH_PERMISSION_LOG=on /bin/bash "$S" hook < <(bash_req "git --git-dir d status # c")
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ "$(cat "$LOG")" = "$(printf '2025-12-13T00:00:00Z\tBash\tgit status')" ]
  rm -f "$LOG"
  run env -u ORCHESTRATE_NOW WAAAGH_PERMISSION_LOG=on /bin/bash "$S" hook < <(bash_req "ls")
  [ "$status" -eq 0 ]
  [[ "$(cat "$LOG")" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$'\t'Bash$'\t'ls$ ]]
}

@test "an unwritable state root: the hook logs nothing and exits 0" {
  # A state root that is a file: mkdir fails.
  : >"$BATS_TEST_TMPDIR/file"
  run env WAAAGH_PERMISSION_LOG=on ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/file" "$S" hook < <(bash_req "ls")
  [ "$status" -eq 0 ]
  [ -z "$output" ]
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

@test "suggest: never a shape whose read-only use has a flag that runs a command or writes a file; git diff, log and show warn" {
  mkdir -p "${LOG%/*}"
  for s in rg tree file "jj status" "jj log" "jj diff" "jj show" "kubectl get" "kubectl describe" "kubectl logs" "cargo tree" \
    "git diff" "git log" "git show" "git blame" "git shortlog" "git status" "gh pr view"; do
    printf '2025-12-13T00:00:00Z\tBash\t%s\n' "$s"
  done >"$LOG"
  run "$S" suggest
  [ "$status" -eq 0 ]
  for bad in rg tree file jj kubectl "cargo tree"; do
    if [[ "$output" == *"($bad"* ]]; then echo "suggested: $bad"; false; fi
  done
  for s in diff log show blame shortlog; do
    [[ "$output" == *$'1\tBash(git '"$s"$':*)\t# also permits --output=FILE, which writes a file'* ]]
  done
  [[ "$output" == *$'1\tBash(git status:*)\n'* || "$output" == *$'1\tBash(git status:*)' ]]
  [[ "$output" != *"git status:*)"$'\t'* ]]
  [[ "$output" == *$'1\tBash(gh pr view:*)\t# also permits --web, which opens a browser, and -R for any repository'* ]]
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

@test "--help prints the header" {
  run "$S" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"Usage: permission-log.sh hook"* ]]
}
