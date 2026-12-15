#!/usr/bin/env bats
# _lib.sh helpers: which repository a script works on when --repo is not given.

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  cat >"$BATS_TEST_TMPDIR/bin/gh" <<STUB
#!/usr/bin/env bash
echo "\$*" >>"$BATS_TEST_TMPDIR/gh-calls"
case "\$*" in
  "repo view --json nameWithOwner") echo '{"nameWithOwner":"from/gh"}' ;;
  *) exit 9 ;;
esac
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/gh"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  CO="$BATS_TEST_TMPDIR/checkout"
  git init -q "$CO"
}

repo_in() { (cd "$CO" && source "$SCRIPTS/_lib.sh" && orch_repo "$@"); }
gh_calls() { if [ -f "$BATS_TEST_TMPDIR/gh-calls" ]; then wc -l <"$BATS_TEST_TMPDIR/gh-calls" | tr -d ' '; else echo 0; fi; }

@test "orch_repo returns an explicit OWNER/REPO as given" {
  run repo_in some/repo
  [ "$output" = some/repo ]
  [ "$(gh_calls)" = 0 ]
}

@test "orch_repo reads a single github.com remote from git, with no gh call, in every URL form" {
  for url in https://github.com/o/r.git https://github.com/o/r git@github.com:o/r.git ssh://git@github.com/o/r.git \
    https://github.com/o/r/ ssh://git@github.com:22/o/r.git https://x-access-token:T@github.com/o/r.git; do
    git -C "$CO" remote remove origin 2>/dev/null || true
    git -C "$CO" remote add origin "$url"
    run repo_in
    [ "$output" = o/r ] || { echo "$url -> $output"; false; }
  done
  [ "$(gh_calls)" = 0 ]
}

@test "orch_repo leaves an ambiguous or foreign checkout to gh" {
  # Two remotes: gh decides which one is the base repository.
  git -C "$CO" remote add origin https://github.com/me/fork.git
  git -C "$CO" remote add upstream https://github.com/o/r.git
  run repo_in
  [ "$output" = from/gh ]
  # One remote, but a `gh repo set-default` choice recorded on it.
  git -C "$CO" remote remove upstream
  git -C "$CO" config remote.origin.gh-resolved base
  run repo_in
  [ "$output" = from/gh ]
  # Another host, a proxy URL, no remote at all.
  for url in https://gitlab.com/o/r.git http://proxy@127.0.0.1:1234/git/o/r; do
    git -C "$CO" remote remove origin
    git -C "$CO" remote add origin "$url"
    run repo_in
    [ "$output" = from/gh ] || { echo "$url -> $output"; false; }
  done
  git -C "$CO" remote remove origin
  run repo_in
  [ "$output" = from/gh ]
  [ "$(gh_calls)" = 5 ]
}

# orch_author: the `gh api user` login, cached per state root, host and hour (#113).
author_stub() {
  cat >"$BATS_TEST_TMPDIR/bin/gh" <<STUB
#!/usr/bin/env bash
echo "\$*" >>"$BATS_TEST_TMPDIR/gh-calls"
[ "\$*" = "api user" ] || exit 9
[ -f "$BATS_TEST_TMPDIR/gh-fail" ] && { echo 'HTTP 502' >&2; exit 1; }
printf '{"login":"%s"}\n' "\$(cat "$BATS_TEST_TMPDIR/login")"
STUB
  echo alice >"$BATS_TEST_TMPDIR/login"
  export ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state" GH_CONFIG_DIR="$BATS_TEST_TMPDIR/ghcfg"
  unset ORCHESTRATE_AUTHOR ORCHESTRATE_AUTHOR_TTL GH_HOST
}
author() { (source "$SCRIPTS/_lib.sh" && orch_author); }

@test "orch_author asks gh once within the TTL and again once it expires" {
  author_stub
  ORCHESTRATE_NOW=1000 run author
  [ "$status" = 0 ]
  [ "$output" = alice ]
  echo bob >"$BATS_TEST_TMPDIR/login"
  ORCHESTRATE_NOW=4599 run author
  [ "$output" = alice ]
  [ "$(gh_calls)" = 1 ]
  [ -f "$ORCHESTRATE_STATE_DIR/.author" ]
  ORCHESTRATE_NOW=4600 run author
  [ "$output" = bob ]
  [ "$(gh_calls)" = 2 ]
  # A shorter TTL, and 0 = no cache.
  ORCHESTRATE_NOW=4610 ORCHESTRATE_AUTHOR_TTL=5 run author
  [ "$(gh_calls)" = 3 ]
  ORCHESTRATE_NOW=4610 ORCHESTRATE_AUTHOR_TTL=0 run author
  [ "$(gh_calls)" = 4 ]
}

@test "orch_author never caches a failed lookup" {
  author_stub
  touch "$BATS_TEST_TMPDIR/gh-fail"
  ORCHESTRATE_NOW=1000 run author
  [ "$status" != 0 ]
  [ "$output" = "HTTP 502" ]
  [ ! -e "$ORCHESTRATE_STATE_DIR/.author" ]
  rm "$BATS_TEST_TMPDIR/gh-fail"
  ORCHESTRATE_NOW=1001 run author
  [ "$output" = alice ]
  [ "$(gh_calls)" = 2 ]
}

@test "orch_author misses the cache on another host, account or token; ORCHESTRATE_AUTHOR wins" {
  author_stub
  ORCHESTRATE_NOW=1000 run author
  GH_HOST=ghe.example.com ORCHESTRATE_NOW=1001 run author
  [ "$(gh_calls)" = 2 ]
  # gh auth switch: the active user in hosts.yml changes (read offline, no gh call).
  mkdir -p "$GH_CONFIG_DIR"
  printf 'github.com:\n    users:\n        alice:\n        bob:\n    git_protocol: https\n    user: bob\n' >"$GH_CONFIG_DIR/hosts.yml"
  ORCHESTRATE_NOW=1002 run author
  ORCHESTRATE_NOW=1003 run author
  [ "$(gh_calls)" = 3 ]
  GH_TOKEN=another-token ORCHESTRATE_NOW=1004 run author
  [ "$(gh_calls)" = 4 ]
  ORCHESTRATE_AUTHOR=carol run author
  [ "$output" = carol ]
  [ "$(gh_calls)" = 4 ]
}

# orch_default_branch: the `gh api repos/...` default branch, cached per repo, host and hour (#518).
branch_stub() {
  cat >"$BATS_TEST_TMPDIR/bin/gh" <<STUB
#!/usr/bin/env bash
echo "\$*" >>"$BATS_TEST_TMPDIR/gh-calls"
[ -f "$BATS_TEST_TMPDIR/gh-fail" ] && { echo 'HTTP 502' >&2; exit 1; }
printf '{"default_branch":%s}\n' "\$(cat "$BATS_TEST_TMPDIR/branch")"
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/gh"
  echo '"main"' >"$BATS_TEST_TMPDIR/branch"
  export ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state"
  unset ORCHESTRATE_DEFAULT_BRANCH_TTL GH_HOST
}
dbranch() { (set -o pipefail; source "$SCRIPTS/_lib.sh" && orch_default_branch "${1:-o/r}"); }

@test "orch_default_branch asks gh once within the TTL and again once it expires" {
  branch_stub
  ORCHESTRATE_NOW=1000 run dbranch
  [ "$status" = 0 ]
  [ "$output" = main ]
  echo '"trunk"' >"$BATS_TEST_TMPDIR/branch"
  ORCHESTRATE_NOW=4599 run dbranch
  [ "$output" = main ]
  [ "$(gh_calls)" = 1 ]
  [ "$(cat "$ORCHESTRATE_STATE_DIR/o__r/.default-branch")" = "1000 github.com main" ]
  ORCHESTRATE_NOW=4600 run dbranch
  [ "$output" = trunk ]
  [ "$(gh_calls)" = 2 ]
}

@test "orch_default_branch with TTL 0 or a non-number always asks gh and writes nothing" {
  branch_stub
  ORCHESTRATE_DEFAULT_BRANCH_TTL=0 ORCHESTRATE_NOW=1000 run dbranch
  ORCHESTRATE_DEFAULT_BRANCH_TTL=0 ORCHESTRATE_NOW=1001 run dbranch
  [ "$output" = main ]
  [ "$(gh_calls)" = 2 ]
  ORCHESTRATE_DEFAULT_BRANCH_TTL=soon ORCHESTRATE_NOW=1002 run dbranch
  [ "$(gh_calls)" = 3 ]
  [ ! -e "$ORCHESTRATE_STATE_DIR" ]
}

@test "orch_default_branch misses the cache for another repo or host" {
  branch_stub
  ORCHESTRATE_NOW=1000 run dbranch
  ORCHESTRATE_NOW=1001 run dbranch o/other
  [ "$(gh_calls)" = 2 ]
  GH_HOST=ghe.example.com ORCHESTRATE_NOW=1002 run dbranch
  [ "$(gh_calls)" = 3 ]
}

@test "orch_default_branch never caches an empty or null answer" {
  branch_stub
  echo null >"$BATS_TEST_TMPDIR/branch"
  ORCHESTRATE_NOW=1000 run dbranch
  [ "$output" = null ]
  [ ! -e "$ORCHESTRATE_STATE_DIR/o__r/.default-branch" ]
  echo '""' >"$BATS_TEST_TMPDIR/branch"
  ORCHESTRATE_NOW=1001 run dbranch
  [ -z "$output" ]
  [ ! -e "$ORCHESTRATE_STATE_DIR/o__r/.default-branch" ]
  [ "$(gh_calls)" = 2 ]
}

@test "orch_default_branch returns nonzero on a gh failure and writes nothing; a failed write is no error" {
  branch_stub
  touch "$BATS_TEST_TMPDIR/gh-fail"
  ORCHESTRATE_NOW=1000 run dbranch
  [ "$status" != 0 ]
  [ ! -e "$ORCHESTRATE_STATE_DIR" ]
  rm "$BATS_TEST_TMPDIR/gh-fail"
  touch "$ORCHESTRATE_STATE_DIR"
  ORCHESTRATE_NOW=1001 run dbranch
  [ "$status" = 0 ]
  [ "$output" = main ]
}

@test "orch_iso gives jq's answer on both paths, including inputs printf reads differently (#112)" {
  source "$SCRIPTS/_lib.sh"
  for t in 0 1 86400 1764000000 -1 -2 -86400 0123 08 09 1.5; do
    want=$(jq -rn --argjson t "$t" '$t | strftime("%Y-%m-%dT%H:%M:%SZ")')
    got=$(orch_iso "$t")
    [ "$got" = "$want" ] || { echo "orch_iso $t: got $got, want $want"; return 1; }
  done
}

@test "orch_conf_get trims space after =, cuts an unquoted inline comment, keeps a quoted one, last duplicate wins" {
  source "$SCRIPTS/_lib.sh"
  f="$BATS_TEST_TMPDIR/c.env"
  printf '# A=no\nA=old\nA=   a.json   # note\nB="x # y"  # tail\nC=\x27q r\x27\nD=a#b\r\nAB=other\n' >"$f"
  [ "$(orch_conf_get "$f" A)" = "a.json" ]
  [ "$(orch_conf_get "$f" B)" = "x # y" ]
  [ "$(orch_conf_get "$f" C)" = "q r" ]
  [ "$(orch_conf_get "$f" D)" = "a#b" ]
  [ -z "$(orch_conf_get "$f" Z)" ]
  [ -z "$(orch_conf_get "$BATS_TEST_TMPDIR/none" A)" ]
}

@test "orch_conf_get takes a quoted value with text after the closing quote whole" {
  source "$SCRIPTS/_lib.sh"
  f="$BATS_TEST_TMPDIR/c.env"
  printf "APPROVE_CMD='./gradlew' recordPaparazzi\nB=\"x\" y  # tail\nC='z'  # only a comment\n" >"$f"
  [ "$(orch_conf_get "$f" APPROVE_CMD)" = "'./gradlew' recordPaparazzi" ]
  [ "$(orch_conf_get "$f" B)" = '"x" y' ]
  [ "$(orch_conf_get "$f" C)" = "z" ]
}

@test "orch_conf_get cuts a comment only outside quotes" {
  source "$SCRIPTS/_lib.sh"
  f="$BATS_TEST_TMPDIR/c.env"
  printf 'A=run --msg "a # b" # note\nB=x --y \x27p # q\x27 z\nC="a # b"\nD=plain # c\n' >"$f"
  [ "$(orch_conf_get "$f" A)" = 'run --msg "a # b"' ]
  [ "$(orch_conf_get "$f" B)" = "x --y 'p # q' z" ]
  [ "$(orch_conf_get "$f" C)" = "a # b" ]
  [ "$(orch_conf_get "$f" D)" = "plain" ]
}

@test "orch_app_login_into: tinkworks-bot[bot] for tinkworks (any case), waaagh-bot[bot] otherwise, ORCHESTRATE_APP_LOGIN first" {
  login() { (unset ORCHESTRATE_APP_LOGIN; source "$SCRIPTS/_lib.sh"; orch_app_login_into v "$1"; echo "$v"); }
  [ "$(login tinkworks/waaagh)" = 'tinkworks-bot[bot]' ]
  [ "$(login TinkWorks/rust-build)" = 'tinkworks-bot[bot]' ]
  [ "$(login kaeawc/dotfiles)" = 'waaagh-bot[bot]' ]
  [ "$(login tinkworks-fork/waaagh)" = 'waaagh-bot[bot]' ]
  [ "$(ORCHESTRATE_APP_LOGIN='other[bot]'; export ORCHESTRATE_APP_LOGIN; source "$SCRIPTS/_lib.sh"; orch_app_login_into v tinkworks/waaagh; echo "$v")" = 'other[bot]' ]
}

@test "orch_app_login_into: an empty or missing repository, or one without a slash, is waaagh-bot[bot] and no error under set -u" {
  run bash -euo pipefail -c 'unset ORCHESTRATE_APP_LOGIN; source "$1/_lib.sh"; orch_app_login_into a ""; orch_app_login_into b noslash; orch_app_login_into c; echo "$a $b $c"' _ "$SCRIPTS"
  [ "$status" -eq 0 ]
  [ "$output" = 'waaagh-bot[bot] waaagh-bot[bot] waaagh-bot[bot]' ]
}
