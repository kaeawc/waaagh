#!/usr/bin/env bats
# orch_state_dir_into: one campaign state dir per repository id, not per name (#667). gh is a stub
# that answers `api repos/OWNER/REPO --jq .id` from $BATS_TEST_TMPDIR/ids and logs every call.

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  ROOT="$ORCHESTRATE_STATE_DIR"
  mkdir -p "$BATS_TEST_TMPDIR/bin" "$ROOT"
  : >"$BATS_TEST_TMPDIR/ids"
  cat >"$BATS_TEST_TMPDIR/bin/gh" <<STUB
#!/usr/bin/env bash
echo "\$*" >>"$BATS_TEST_TMPDIR/gh-calls"
[ ! -f "$BATS_TEST_TMPDIR/offline" ] || { echo "dial tcp: lookup api.github.com: no such host" >&2; exit 1; }
if [ "\${1:-}" = api ] && [ "\${3:-}" = --jq ] && [ "\${4:-}" = .id ]; then
  id=\$(awk -v r="\${2#repos/}" '\$1 == r { print \$2 }' "$BATS_TEST_TMPDIR/ids")
  [ -n "\$id" ] || { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }
  echo "\$id"
  exit 0
fi
exit 9
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/gh"
  # test_helper turns the id read off for every other suite; this one tests it.
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH" ORCHESTRATE_REPO_ID_LOOKUP=on
}

sdir() { (source "$SCRIPTS/_lib.sh" && orch_state_dir_into d "$1" && echo "$d"); }
# create NAME SLUG: the create path alone, as when NAME appears after orch_state_dir_into's check.
create() { (source "$SCRIPTS/_lib.sh" && _orch_state_dir_create d "$ROOT" "$1" "$2" && echo "$d"); }
gh_calls() { if [ -f "$BATS_TEST_TMPDIR/gh-calls" ]; then wc -l <"$BATS_TEST_TMPDIR/gh-calls" | tr -d ' '; else echo 0; fi; }

@test "two names for one repository id resolve to one dir, with one notice" {
  printf '%s\n' "kaeawc/simee 1467232885" "auto-mobile-oss/simee 1467232885" "o/other 7" >"$BATS_TEST_TMPDIR/ids"
  mkdir -p "$ROOT/o__other"
  run sdir kaeawc/simee
  [ "$status" = 0 ]
  [ "$output" = "$ROOT/kaeawc__simee" ]
  [ "$(cat "$ROOT/kaeawc__simee/repo-id")" = 1467232885 ]
  run --separate-stderr sdir auto-mobile-oss/simee
  [ "$status" = 0 ]
  [ "$output" = "$ROOT/kaeawc__simee" ]
  [[ "$stderr" == *"repository 1467232885"*kaeawc__simee* ]]
  [ -L "$ROOT/auto-mobile-oss__simee" ]
  [ "$(readlink "$ROOT/auto-mobile-oss__simee")" = kaeawc__simee ]
  n=$(gh_calls)
  # Later calls by either name: the same dir, no gh call, no notice.
  run --separate-stderr sdir auto-mobile-oss/simee
  [ "$output" = "$ROOT/kaeawc__simee" ]
  [ -z "$stderr" ]
  [ "$(gh_calls)" = "$n" ]
}

@test "a transfer's old dir without repo-id is found by its repo name and pinned" {
  printf '%s\n' "kaeawc/simee 42" "auto-mobile-oss/simee 42" >"$BATS_TEST_TMPDIR/ids"
  mkdir -p "$ROOT/kaeawc__simee"
  echo campaign >"$ROOT/kaeawc__simee/reviews.tsv"
  run --separate-stderr sdir auto-mobile-oss/simee
  [ "$status" = 0 ]
  [ "$output" = "$ROOT/kaeawc__simee" ]
  [ "$(cat "$ROOT/kaeawc__simee/repo-id")" = 42 ]
  [ "$(cat "$ROOT/auto-mobile-oss__simee/reviews.tsv")" = campaign ]
}

@test "an existing dir is reused with zero gh calls, repo-id or not" {
  mkdir -p "$ROOT/o__r" "$ROOT/o__s"
  echo 5 >"$ROOT/o__s/repo-id"
  for i in 1 2 3; do
    run sdir o/r
    [ "$output" = "$ROOT/o__r" ]
    run sdir o/s
    [ "$output" = "$ROOT/o__s" ]
  done
  [ "$(gh_calls)" = 0 ]
  [ ! -e "$ROOT/o__r/repo-id" ]
}

@test "the first dir in an empty state root is made with no gh call" {
  run sdir o/r
  [ "$status" = 0 ]
  [ "$output" = "$ROOT/o__r" ]
  [ -d "$ROOT/o__r" ]
  [ "$(gh_calls)" = 0 ]
}

@test "a failed lookup makes the dir as before, with no repo-id, and does not fail" {
  mkdir -p "$ROOT/o__other"
  touch "$BATS_TEST_TMPDIR/offline"
  run --separate-stderr sdir o/r
  [ "$status" = 0 ]
  [ "$output" = "$ROOT/o__r" ]
  [ -d "$ROOT/o__r" ]
  [ ! -L "$ROOT/o__r" ]
  [ ! -e "$ROOT/o__r/repo-id" ]
  [ "$(gh_calls)" -ge 1 ]
  rm "$BATS_TEST_TMPDIR/offline"
  # Not found (no such id) is the same.
  run sdir o/q
  [ "$status" = 0 ]
  [ -d "$ROOT/o__q" ]
  [ ! -e "$ROOT/o__q/repo-id" ]
}

@test "a new name whose id matches no dir gets its own dir with repo-id" {
  printf '%s\n' "o/r 1" "o/other 2" >"$BATS_TEST_TMPDIR/ids"
  mkdir -p "$ROOT/o__other"
  echo 2 >"$ROOT/o__other/repo-id"
  run --separate-stderr sdir o/r
  [ "$output" = "$ROOT/o__r" ]
  [ ! -L "$ROOT/o__r" ]
  [ -z "$stderr" ]
  [ "$(cat "$ROOT/o__r/repo-id")" = 1 ]
}

@test "two existing dirs that share an id are reported once" {
  printf '%s\n' "a/x 9" "b/x 9" "c/x 9" >"$BATS_TEST_TMPDIR/ids"
  mkdir -p "$ROOT/a__x" "$ROOT/b__x"
  echo 9 >"$ROOT/a__x/repo-id"
  echo 9 >"$ROOT/b__x/repo-id"
  run --separate-stderr sdir c/x
  [ "$output" = "$ROOT/a__x" ]
  [[ "$stderr" == *"more than one campaign state dir"*a__x*b__x* ]]
  [ -e "$ROOT/.repo-id-dup-9" ]
  rm "$ROOT/c__x"
  run --separate-stderr sdir c/x
  [ "$output" = "$ROOT/a__x" ]
  [[ "$stderr" != *"more than one"* ]]
}

@test "orch_default_branch pins an existing dir from the answer it reads, and reports a duplicate once" {
  cat >"$BATS_TEST_TMPDIR/bin/gh" <<STUB
#!/usr/bin/env bash
echo "\$*" >>"$BATS_TEST_TMPDIR/gh-calls"
printf '{"default_branch":"main","id":77}\n'
STUB
  mkdir -p "$ROOT/o__r" "$ROOT/old__r"
  echo 77 >"$ROOT/old__r/repo-id"
  run --separate-stderr bash -c 'source "$1/_lib.sh" && orch_default_branch o/r' _ "$SCRIPTS"
  [ "$status" = 0 ]
  [ "$output" = main ]
  [ "$(cat "$ROOT/o__r/repo-id")" = 77 ]
  [[ "$stderr" == *"repository 77 has more than one"* ]]
  [ "$(gh_calls)" = 1 ]
}

@test "ORCHESTRATE_STATE_DIR is the root, as before" {
  export ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/elsewhere"
  run sdir o/r
  [ "$status" = 0 ]
  [ "$output" = "$BATS_TEST_TMPDIR/elsewhere/o__r" ]
  [ -d "$BATS_TEST_TMPDIR/elsewhere/o__r" ]
  [ ! -e "$ROOT/o__r" ]
}

@test "the test helper's default turns the id read off: no gh call from any other suite" {
  printf '%s\n' "o/r 1" "o/other 1" >"$BATS_TEST_TMPDIR/ids"
  mkdir -p "$ROOT/o__other"
  echo 1 >"$ROOT/o__other/repo-id"
  ORCHESTRATE_REPO_ID_LOOKUP=off run --separate-stderr sdir o/r
  [ "$status" = 0 ]
  [ "$output" = "$ROOT/o__r" ]
  [ ! -L "$ROOT/o__r" ]
  [ "$(gh_calls)" = 0 ]
}

@test "the same link made meanwhile by another caller: used, no self-loop inside, no second notice" {
  printf '%s\n' "kaeawc/simee 5" "auto-mobile-oss/simee 5" >"$BATS_TEST_TMPDIR/ids"
  mkdir -p "$ROOT/kaeawc__simee"
  echo 5 >"$ROOT/kaeawc__simee/repo-id"
  ln -s kaeawc__simee "$ROOT/auto-mobile-oss__simee"
  run --separate-stderr create auto-mobile-oss__simee auto-mobile-oss/simee
  [ "$status" = 0 ]
  [ "$output" = "$ROOT/kaeawc__simee" ]
  [ -z "$stderr" ]
  [ ! -e "$ROOT/kaeawc__simee/kaeawc__simee" ]
  [ ! -L "$ROOT/kaeawc__simee/kaeawc__simee" ]
  [ "$(readlink "$ROOT/auto-mobile-oss__simee")" = kaeawc__simee ]
}

@test "a real dir made meanwhile under the name: that dir is used, with no stray link inside it" {
  printf '%s\n' "kaeawc/simee 5" "auto-mobile-oss/simee 5" >"$BATS_TEST_TMPDIR/ids"
  mkdir -p "$ROOT/kaeawc__simee" "$ROOT/auto-mobile-oss__simee"
  echo 5 >"$ROOT/kaeawc__simee/repo-id"
  run --separate-stderr create auto-mobile-oss__simee auto-mobile-oss/simee
  [ "$status" = 0 ]
  [ "$output" = "$ROOT/auto-mobile-oss__simee" ]
  [[ "$stderr" != *"links there"* ]]
  [ ! -L "$ROOT/auto-mobile-oss__simee" ]
  [ ! -e "$ROOT/auto-mobile-oss__simee/kaeawc__simee" ]
  [ ! -L "$ROOT/auto-mobile-oss__simee/kaeawc__simee" ]
  # Every later call by that name agrees.
  run sdir auto-mobile-oss/simee
  [ "$output" = "$ROOT/auto-mobile-oss__simee" ]
}

@test "a dangling alias is removed and the name resolves again to an existing dir" {
  printf '%s\n' "kaeawc/simee 5" "auto-mobile-oss/simee 5" "o/other 6" >"$BATS_TEST_TMPDIR/ids"
  mkdir -p "$ROOT/o__other"
  ln -s kaeawc__simee "$ROOT/auto-mobile-oss__simee"   # its dir is gone
  run --separate-stderr sdir auto-mobile-oss/simee
  [ "$status" = 0 ]
  [ "$output" = "$ROOT/auto-mobile-oss__simee" ]
  [ -d "$output" ]
  [ ! -L "$output" ]
  [[ "$stderr" == *"linked to kaeawc__simee, which is gone: removed the link"* ]]
  [[ "$stderr" != *"File exists"* ]]
  [ "$(cat "$output/repo-id")" = 5 ]
  # Dangling toward a name whose dir was renamed: it links to the dir that holds the id now.
  rm -rf "$ROOT/auto-mobile-oss__simee"
  mkdir -p "$ROOT/kaeawc__simee2"
  echo 5 >"$ROOT/kaeawc__simee2/repo-id"
  ln -s kaeawc__simee "$ROOT/auto-mobile-oss__simee"
  run --separate-stderr sdir auto-mobile-oss/simee
  [ "$status" = 0 ]
  [ "$output" = "$ROOT/kaeawc__simee2" ]
  [ "$(readlink "$ROOT/auto-mobile-oss__simee")" = kaeawc__simee2 ]
}

@test "a dangling link the owner made to elsewhere is left alone (#729 review)" {
  printf '%s\n' "o/r 7" "o/other 6" >"$BATS_TEST_TMPDIR/ids"
  mkdir -p "$ROOT/o__other"
  ln -s "$BATS_TEST_TMPDIR/unmounted/o__r" "$ROOT/o__r"
  run --separate-stderr sdir o/r
  [ "$status" = 0 ]
  [ "$output" = "$ROOT/o__r" ]
  [ -L "$ROOT/o__r" ]
  [ "$(readlink "$ROOT/o__r")" = "$BATS_TEST_TMPDIR/unmounted/o__r" ]
  [[ "$stderr" == *"which is missing: left as is"* ]]
  [ "$(gh_calls)" = 0 ]
}
