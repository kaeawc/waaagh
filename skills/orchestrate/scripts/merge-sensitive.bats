#!/usr/bin/env bats
# Self-test for merge-sensitive.sh and its use by pr-merge.sh and merge-queue.sh: stubbed gh, real
# git for the merge-result check.
# Run: bats scripts/merge-sensitive.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  export ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state" ORCHESTRATE_AUTHOR=me ORCHESTRATE_NOW=1790510400 ORCHESTRATE_READ_SLEEP=0
  unset ORCHESTRATE_MERGE_SENSITIVE ORCHESTRATE_DIRECT_MERGE ORCHESTRATE_SENSITIVE_LOCK_TTL
  FX="$BATS_TEST_TMPDIR/fx"; mkdir -p "$FX" "$BATS_TEST_TMPDIR/bin"
  STATE="$ORCHESTRATE_STATE_DIR/o__r"
  export FX PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  HEAD=abcdef1234567890abcdef1234567890abcdef12
  echo "$HEAD" >"$FX/head"
  echo 0 >"$FX/behind"
  printf 'src/app.ts\n' >"$FX/files"
  cat >"$BATS_TEST_TMPDIR/bin/gh" <<'STUB'
#!/usr/bin/env bash
all="$*"
echo "$all" >>"$FX/calls"
case "$all" in
  # Version constants (#449): each PR's added lines from $FX/added-N, the open PRs ($FX/open.json
  # through the call's own --jq), the file on main and at the head.
  "api --paginate repos/o/r/pulls/"*"/files"*".patch"*) n=${3#repos/o/r/pulls/}; n=${n%%/*}
    [ ! -f "$FX/patch-fail-$n" ] || { echo "HTTP 502" >&2; exit 1; }; cat "$FX/added-$n" 2>/dev/null ;;
  "pr list"*) q=""; while (($#)); do [ "$1" != --jq ] || q=$2; shift; done; jq -r "$q" "$FX/open.json" ;;
  "api repos/o/r/contents/src/cache.ts?ref=main "*) cat "$FX/main-file" ;;
  "api repos/o/r/contents/src/cache.ts?ref="*) r=${2#*ref=} # $FX/file-<ref> (default: head-file)
    [ ! -f "$FX/file-fail-$r" ] || { echo "HTTP 502" >&2; exit 1; }; cat "$FX/file-$r" 2>/dev/null || cat "$FX/head-file" ;;
  # The PR's commits, "SHA PARENT..." rows from $FX/commits (#554; default: none).
  "api --paginate repos/o/r/pulls/5/commits"*) [ ! -f "$FX/commits-fail" ] || { echo "HTTP 502" >&2; exit 1; }
    cat "$FX/commits" 2>/dev/null || true ;;
  # The rivals' states (#555): the call's own --jq over $FX/graphql.json.
  "api graphql"*) [ ! -f "$FX/graphql-fail" ] || { echo "HTTP 502" >&2; exit 1; }
    q=""; while (($#)); do [ "$1" != --jq ] || q=$2; shift; done; jq -r "$q" "$FX/graphql.json" ;;
  "api --paginate repos/o/r/pulls/5/files"*) [ ! -f "$FX/files-fail" ] || { echo "HTTP 404" >&2; exit 1; }; cat "$FX/files" ;;
  "api repos/o/r/pulls/5 "*) [ ! -f "$FX/base-fail" ] || { echo "HTTP 502" >&2; exit 1; }; echo main ;;
  # All of a 250+ commit PR's commits from its head (#575): "SHA PARENT..." rows.
  "api --paginate repos/o/r/compare/main..."*) [ ! -f "$FX/compare-fail" ] || { echo "HTTP 502" >&2; exit 1; }
    cat "$FX/compare-commits" 2>/dev/null || true ;;
  "api repos/o/r/compare/main..."*) cat "$FX/behind" ;;
  "api repos/o/r/compare/"*"...main "*) [ ! -f "$FX/drift-fail" ] || { echo "HTTP 502" >&2; exit 1; }
    cat "$FX/drift" 2>/dev/null || cat "$FX/files" ;; # the base's drift (default: the PR's files)
  "pr view"*) if [ -f "$FX/merged" ]; then echo '{"state":"MERGED","mergeCommit":{"oid":"feedface"}}';
    else jq -n --arg h "$(cat "$FX/head")" '{state: "OPEN", isDraft: false, isCrossRepository: false,
      headRefOid: $h, author: {login: "me"}, mergeable: "MERGEABLE", autoMergeRequest: null}'; fi ;;
  "pr merge"*) echo MERGED >"$FX/merged" ;;
  *) echo "unexpected gh call: $all" >&2; exit 9 ;;
esac
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/gh"
}

ms() { "$SCRIPTS/merge-sensitive.sh" "$1" --repo o/r --pr 5 "${@:2}"; }
# pr-merge.sh in direct mode with evidence: only the identity, head and sensitive-path gates run.
merge() { ORCHESTRATE_DIRECT_MERGE=1 "$SCRIPTS/pr-merge.sh" --repo o/r --pr 5 --head "${HEAD:0:9}" --evidence test "$@"; }

@test "no patterns configured: clear, and GitHub is not read" {
  run ms check --head "$HEAD"
  [ "$status" -eq 0 ]
  [[ "$output" == "clear: no merge-sensitive paths configured" ]]
  [ ! -f "$FX/calls" ]
  run ms paths
  [ "$status" -eq 0 ] && [ -z "$output" ]
}

@test "paths: globs, directory prefixes and renamed-from names match; comments ignored" {
  mkdir -p "$STATE"
  printf '# catalogs\ngradle/libs.versions.toml\n\nweb/budget*.test.ts  # size\ncontracts/\nnever/*\n' >"$STATE/merge-sensitive"
  printf 'src/a.ts\nweb/budget.size.test.ts\ncontracts/v1/api.json\nold/libs.toml\ngradle/libs.versions.toml\n' >"$FX/files"
  run ms paths
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'gradle/libs.versions.toml\nweb/budget*.test.ts\ncontracts/')" ]
}

@test "paths: patterns also come from ORCHESTRATE_MERGE_SENSITIVE, comma-separated" {
  export ORCHESTRATE_MERGE_SENSITIVE="docs/,src/*.ts"
  run ms paths
  [ "$status" -eq 0 ] && [ "$output" = "src/*.ts" ]
}

@test "check: a PR that touches no sensitive path is clear without comparing" {
  export ORCHESTRATE_MERGE_SENSITIVE="gradle/libs.versions.toml"
  run ms check --head "$HEAD"
  [ "$status" -eq 0 ]
  [[ "$output" == "clear: PR 5 touches no merge-sensitive path" ]]
  ! grep -q compare "$FX/calls"
}

@test "check: touching a sensitive path with the base contained is clear; behind is stale" {
  export ORCHESTRATE_MERGE_SENSITIVE="src/"
  run ms check --head "$HEAD"
  [ "$status" -eq 0 ]
  [[ "$output" == "clear: PR 5 touches src/ and its head contains main" ]]
  echo 2 >"$FX/behind"
  run ms check --head "$HEAD"
  [ "$status" -eq 3 ]
  [[ "$output" == "stale: PR 5 touches merge-sensitive src/ and is 2 commit(s) behind main, which touch src/; merge main in"* ]]
}

@test "check: an unreadable file list is unverified, never clear" {
  export ORCHESTRATE_MERGE_SENSITIVE="src/"
  touch "$FX/files-fail"
  run ms check --head "$HEAD"
  [ "$status" -eq 9 ]
  [[ "$output" == unverified:* ]]
}

# version_constants: CACHE_SCHEMA_VERSION in src/cache.ts is configured; main has 7, PR 5 sets 8.
version_constants() {
  mkdir -p "$STATE"
  printf '# schema versions\n\nsrc/cache.ts export const CACHE_SCHEMA_VERSION = ([0-9]+);\n' >"$STATE/version-constants"
  printf 'src/cache.ts\n' >"$FX/files"
  printf 'export const CACHE_SCHEMA_VERSION = 7;\n' >"$FX/main-file"
  printf 'src/cache.ts\texport const CACHE_SCHEMA_VERSION = 8;\n' >"$FX/added-5"
  echo '[{"number":5,"isDraft":false,"files":[{"path":"src/cache.ts"}]}]' >"$FX/open.json"
}
# open_pr N DRAFT FILE...: one open PR row for $FX/open.json.
open_pr() { jq -nc --argjson n "$1" --argjson d "$2" '{number: $n, isDraft: $d, files: [$ARGS.positional[] | {path: .}]}' --args "${@:3}"; }

@test "version constants: two open PRs bumping the same constant flag the later one stale (#449)" {
  version_constants
  printf 'src/cache.ts\t// a comment\nsrc/cache.ts\texport const CACHE_SCHEMA_VERSION = 8;\n' >"$FX/added-4"
  printf 'src/other.ts\texport const CACHE_SCHEMA_VERSION = 8;\n' >"$FX/added-3"
  jq -s . <(open_pr 3 false src/other.ts src/cache.ts) <(open_pr 4 false src/cache.ts) <(open_pr 5 false src/cache.ts) <(open_pr 6 false src/cache.ts) >"$FX/open.json"
  run ms paths
  [ "$status" -eq 0 ]
  [ "$output" = "src/cache.ts" ]
  run ms check --head "$HEAD"
  [ "$status" -eq 3 ]
  [ "$output" = "stale: PR 5 sets version constant src/cache.ts to 8 (export const CACHE_SCHEMA_VERSION = 8;), which earlier open PR #4 sets to 8; after #4 merges, take the next value" ]
  grep -q -- "pr list --repo o/r --state open --base main --limit 1000" "$FX/calls"
  # The rival goes to the sidecar; the stale file keeps three fields for older readers (#573),
  # then the line that ends the entries a sidecar line may name (#582).
  [ "$(cat "$STATE/version-constants.stale")" = "$(printf '5 src/cache.ts 8\n#rivals-end')" ]
  [ "$(cat "$STATE/version-constants.rivals")" = "5 src/cache.ts 8 4" ]
  # pr-merge.sh reaches the same verdict through the recorded entry: refused stale, nothing merged.
  printf 'export const CACHE_SCHEMA_VERSION = 8;\n' >"$FX/head-file"
  run merge
  [ "$status" -eq 11 ]
  [[ "$output" == "stale: PR 5 sets version constant src/cache.ts to"* ]]
  run ! grep -q "pr merge" "$FX/calls"
  # Only a later PR (6) bumps it too: PR 5 is the first, and clear.
  rm "$STATE/version-constants.stale"
  jq -s . <(open_pr 5 false src/cache.ts) <(open_pr 6 false src/cache.ts) >"$FX/open.json"
  cp "$FX/added-5" "$FX/added-6"
  run ms check --head "$HEAD"
  [ "$status" -eq 0 ]
  [ "$output" = "clear: PR 5 touches src/cache.ts and its head contains main" ]
}

@test "version constants: an earlier PR that is a draft, or sets a lower value, does not hold the later one (#449)" {
  version_constants
  printf 'src/cache.ts\texport const CACHE_SCHEMA_VERSION = 8;\n' >"$FX/added-3"
  printf 'src/cache.ts\texport const CACHE_SCHEMA_VERSION = 8;\n' >"$FX/added-4"
  printf 'src/cache.ts\texport const CACHE_SCHEMA_VERSION = 9;\n' >"$FX/added-5"
  jq -s . <(open_pr 3 true src/cache.ts) <(open_pr 4 false src/cache.ts) <(open_pr 5 false src/cache.ts) >"$FX/open.json"
  run ms check --head "$HEAD"
  [ "$status" -eq 0 ]
  [ "$output" = "clear: PR 5 touches src/cache.ts and its head contains main" ]
  # The draft's patch is never read; #4's is, and its 8 is below 9.
  run ! grep -q "pulls/3/files" "$FX/calls"
  grep -q "pulls/4/files" "$FX/calls"
  [ ! -f "$STATE/version-constants.stale" ]
}

@test "version constants: after main is merged in the diff no longer shows the bump, and it stays stale; the next value clears it (#449)" {
  version_constants
  printf 'export const CACHE_SCHEMA_VERSION = 8;\n' >"$FX/main-file"
  echo 1 >"$FX/behind"
  run ms check --head "$HEAD"
  [ "$status" -eq 3 ]
  [ "$output" = "stale: PR 5 sets version constant src/cache.ts to 8 (export const CACHE_SCHEMA_VERSION = 8;) and main already has 8; take the next value, merge main in and wait for a green run" ]
  [ "$(cat "$STATE/version-constants.stale")" = "5 src/cache.ts 8" ]
  # Main merged in: both sides made the same edit, so the PR's files and patch no longer show it.
  echo 0 >"$FX/behind"
  printf 'src/app.ts\n' >"$FX/files"
  printf 'src/app.ts\tconst x = 1;\n' >"$FX/added-5"
  printf 'export const CACHE_SCHEMA_VERSION = 8;\n' >"$FX/head-file"
  run ms paths
  [ "$output" = "src/cache.ts" ]
  run ms check --head "$HEAD"
  [ "$status" -eq 3 ]
  [ "$output" = "stale: PR 5 sets version constant src/cache.ts to 8 at abcdef123, recorded stale at 8 (main has 8); take a value above both and wait for a green run (to drop the bump instead, delete the PR's line from $STATE/version-constants.stale by hand)" ]
  run merge
  [ "$status" -eq 11 ]
  run ! grep -q "pr merge" "$FX/calls"
  # The lane takes the next value: above the record and main, the entry goes and it is clear.
  printf 'src/cache.ts\n' >"$FX/files"
  printf 'src/cache.ts\texport const CACHE_SCHEMA_VERSION = 9;\n' >"$FX/added-5"
  printf 'export const CACHE_SCHEMA_VERSION = 9;\n' >"$FX/head-file"
  run ms check --head "$HEAD"
  [ "$status" -eq 0 ]
  [ "$output" = "clear: PR 5 touches src/cache.ts and its head contains main" ]
  [ ! -s "$STATE/version-constants.stale" ]
}

@test "version constants: a recorded verdict holds a lower value than main's; another PR's entry is kept (#449)" {
  version_constants
  printf '4 src/cache.ts 8\n5 src/cache.ts 8\n' >"$STATE/version-constants.stale"
  printf 'export const CACHE_SCHEMA_VERSION = 10;\n' >"$FX/main-file"
  printf 'export const CACHE_SCHEMA_VERSION = 9;\n' >"$FX/head-file"
  run ms check --head "$HEAD"
  [ "$status" -eq 3 ]
  [[ "$output" == "stale: PR 5 sets version constant src/cache.ts to 9 at abcdef123, recorded stale at 8 (main has 10)"* ]]
  printf 'export const CACHE_SCHEMA_VERSION = 11;\n' >"$FX/head-file"
  printf 'src/cache.ts\texport const CACHE_SCHEMA_VERSION = 11;\n' >"$FX/added-5"
  run ms check --head "$HEAD"
  [ "$status" -eq 0 ]
  [ "$(cat "$STATE/version-constants.stale")" = "4 src/cache.ts 8" ]
}

@test "version constants: a regex grep -E rejects is unverified, naming its line (#449)" {
  version_constants
  printf 'src/cache.ts CACHE_SCHEMA_VERSION = ([0-9]+\n' >>"$STATE/version-constants"
  run ms check --head "$HEAD"
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: $STATE/version-constants line 4: grep -E rejects the regex CACHE_SCHEMA_VERSION = ([0-9]+" ]
}

@test "version constants: an unreadable patch, file or open-PR list is unverified, never clear (#449)" {
  version_constants
  jq -s . <(open_pr 4 false src/cache.ts) <(open_pr 5 false src/cache.ts) >"$FX/open.json"
  cp "$FX/added-5" "$FX/added-4"
  touch "$FX/patch-fail-4"
  run ms check --head "$HEAD"
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: the patch of PR 4 could not be read" ]
  rm "$FX/open.json"
  run ms check --head "$HEAD"
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: the open PRs could not be read" ]
  rm "$FX/main-file"
  run ms check --head "$HEAD"
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: src/cache.ts could not be read on main" ]
  touch "$FX/patch-fail-5"
  run ms check --head "$HEAD"
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: the patch of PR 5 could not be read" ]
  echo "5 src/cache.ts 8" >"$STATE/version-constants.stale"
  run ms check --head "$HEAD"
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: src/cache.ts could not be read at abcdef123" ]
}

@test "version constants: no constants file, check reads and says exactly what it did before (#449)" {
  export ORCHESTRATE_MERGE_SENSITIVE="src/"
  printf 'src/cache.ts\n' >"$FX/files"
  printf 'src/cache.ts\texport const CACHE_SCHEMA_VERSION = 8;\n' >"$FX/added-5"
  run ms check --head "$HEAD"
  [ "$status" -eq 0 ]
  [ "$output" = "clear: PR 5 touches src/ and its head contains main" ]
  [ "$(sed 's/ --jq.*//' "$FX/calls")" = "$(printf 'api --paginate repos/o/r/pulls/5/files?per_page=100\napi repos/o/r/pulls/5\napi repos/o/r/compare/main...%s' "$HEAD")" ]
  run ms paths
  [ "$output" = "src/" ]
}

# hidden_chain OWN: PR 5's head ($HEAD) merges main (parent B) into its own commit C1, cut from
# main at F. cache.ts is 7 at F, OWN at C1 (7: C1 never set it) and 8 at the head and on main;
# the PR's files and patch no longer show it (#554).
hidden_chain() {
  version_constants
  F=f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0 C1=c1c1c1c1c1c1c1c1c1c1c1c1c1c1c1c1c1c1c1c1 B=b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0
  printf '%s %s %s\n%s %s\n' "$HEAD" "$C1" "$B" "$C1" "$F" >"$FX/commits"
  printf 'export const CACHE_SCHEMA_VERSION = 7;\n' >"$FX/file-$F"
  printf 'export const CACHE_SCHEMA_VERSION = %s;\n' "$1" >"$FX/file-$C1"
  printf 'export const CACHE_SCHEMA_VERSION = 8;\n' >"$FX/head-file"
  printf 'export const CACHE_SCHEMA_VERSION = 8;\n' >"$FX/main-file"
  printf 'src/app.ts\n' >"$FX/files"
  printf 'src/app.ts\tconst x = 1;\n' >"$FX/added-5"
}

@test "version constants: a PR that bumped 7->8, then merged a main that also bumped to 8 outside the queue, is still stale (#554)" {
  hidden_chain 8
  run ms paths
  [ "$status" -eq 0 ]
  [ "$output" = "src/cache.ts" ]
  run ms check --head "$HEAD"
  [ "$status" -eq 3 ]
  [ "$output" = "stale: PR 5 sets version constant src/cache.ts to 8 (its own commits at abcdef123; a merge of main hides it from the diff) and main already has 8; take the next value, merge main in and wait for a green run" ]
  [ "$(cat "$STATE/version-constants.stale")" = "5 src/cache.ts 8" ]
  grep -q "pulls/5/commits" "$FX/calls"
  run merge
  [ "$status" -eq 11 ]
  run ! grep -q "pr merge" "$FX/calls"
  # The lane takes 9: above the record and main, the diff shows it again, and it is clear.
  printf 'src/cache.ts\n' >"$FX/files"
  printf 'src/cache.ts\texport const CACHE_SCHEMA_VERSION = 9;\n' >"$FX/added-5"
  printf 'export const CACHE_SCHEMA_VERSION = 9;\n' >"$FX/head-file"
  run ms check --head "$HEAD"
  [ "$status" -eq 0 ]
  [ "$output" = "clear: PR 5 touches src/cache.ts and its head contains main" ]
  [ ! -s "$STATE/version-constants.stale" ]
}

@test "version constants: a PR whose own commits never set the constant is clear after a main merge that bumped it; no base merge reads no file (#554)" {
  hidden_chain 7
  run ms paths
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  run ms check --head "$HEAD"
  [ "$status" -eq 0 ]
  [ "$output" = "clear: PR 5 touches no merge-sensitive path" ]
  [ ! -f "$STATE/version-constants.stale" ]
  # The head equal to the fork point: nothing past those two reads.
  printf 'export const CACHE_SCHEMA_VERSION = 7;\n' >"$FX/head-file"
  : >"$FX/calls"
  run ms paths
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ "$(grep -c "contents/src/cache.ts" "$FX/calls")" -eq 2 ]
  # A chain with no merge of main: the diff shows every bump, so no file is read.
  printf '%s %s\n%s %s\n' "$HEAD" "$C1" "$C1" "$F" >"$FX/commits"
  : >"$FX/calls"
  run ms paths
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  run ! grep -q "contents/" "$FX/calls"
}

@test "version constants: unreadable commits, a head not among them, or an unreadable file is unverified, never clear (#554)" {
  hidden_chain 8
  touch "$FX/commits-fail"
  run ms paths
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: the commits of PR 5 could not be read" ]
  rm "$FX/commits-fail"
  printf '%s %s\n' "$C1" "$F" >"$FX/commits"
  run ms check --head "$HEAD"
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: the head abcdef123 of PR 5 is not among its commits (250+ commits, or the head moved)" ]
  printf '%s %s %s\n%s %s\n' "$HEAD" "$C1" "$B" "$C1" "$F" >"$FX/commits"
  for r in "$HEAD" "$F" "$C1"; do
    touch "$FX/file-fail-$r"
    run ms check --head "$HEAD"
    [ "$status" -eq 9 ]
    [ "$output" = "unverified: src/cache.ts could not be read at ${r:0:9}" ]
    rm "$FX/file-fail-$r"
  done
}

@test "version constants: a hidden bump is still stale when the constant's regex has a backslash (#554)" {
  hidden_chain 8
  printf 'src/cache.ts export const CACHE_SCHEMA_VERSION = ([0-9]+)\\.?;\n' >"$STATE/version-constants"
  run ms check --head "$HEAD"
  [ "$status" -eq 3 ]
  [ "$output" = "stale: PR 5 sets version constant src/cache.ts to 8 (its own commits at abcdef123; a merge of main hides it from the diff) and main already has 8; take the next value, merge main in and wait for a green run" ]
}

# two_merges OWN2: PR 5's head ($HEAD) merges main (B2) into its own C2, whose parent M1 merges
# main (B) into its own C1, cut from main at F. cache.ts is 7 at F, 8 at C1 and M1, OWN2 at C2,
# and 8 at the head and on main (#554).
two_merges() {
  hidden_chain 8
  C2=c2c2c2c2c2c2c2c2c2c2c2c2c2c2c2c2c2c2c2c2 M1=e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1 B2=b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2
  printf '%s %s %s\n%s %s\n%s %s %s\n%s %s\n' "$HEAD" "$C2" "$B2" "$C2" "$M1" "$M1" "$C1" "$B" "$C1" "$F" >"$FX/commits"
  printf 'export const CACHE_SCHEMA_VERSION = 8;\n' >"$FX/file-$M1"
  printf 'export const CACHE_SCHEMA_VERSION = %s;\n' "$1" >"$FX/file-$C2"
}

@test "version constants: a bump the PR's own commits reverted is not its own; one below two merges of main still is (#554)" {
  two_merges 7
  run ms paths
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  run ms check --head "$HEAD"
  [ "$status" -eq 0 ]
  [ "$output" = "clear: PR 5 touches no merge-sensitive path" ]
  [ ! -f "$STATE/version-constants.stale" ]
  two_merges 8
  run ms check --head "$HEAD"
  [ "$status" -eq 3 ]
  [[ "$output" == "stale: PR 5 sets version constant src/cache.ts to 8 (its own commits at abcdef123;"* ]]
  # The stretch below the head starts at the merge M1, whose value is read on its own.
  rm "$STATE/version-constants.stale"
  touch "$FX/file-fail-$M1"
  run ms check --head "$HEAD"
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: src/cache.ts could not be read at e1e1e1e1e" ]
}

@test "version constants: paths with a capped commit list and no --head, two tips, an octopus that changes it or a merge onto main is unverified, never clear (#554, #575)" {
  hidden_chain 8
  # 250 commits, the most GitHub lists: the head may be past them, so pr-merge attempts nothing.
  for i in $(seq 1 250); do printf '%040d %040d\n' "$i" "$((i - 1))"; done >"$FX/commits"
  run ms paths
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: PR 5 has 250+ commits (GitHub lists no more) and no --head was given, so a version bump hidden by a merge of the base cannot be ruled out" ]
  # pr-merge.sh passes its head (#575): the walk reads the compare, and a failed one attempts nothing.
  touch "$FX/compare-fail"
  run ms paths --head "$HEAD"
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: the commits of PR 5 (250+) could not be read from abcdef123" ]
  run merge
  [ "$status" -eq 9 ]
  run ! grep -q "pr merge" "$FX/calls"
  grep -q -- "api --paginate repos/o/r/compare/main...$HEAD?per_page=100" "$FX/calls"
  sed -i.bak '$d' "$FX/commits"
  run ms paths
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  printf '%s %s\n%s %s\n' "$C1" "$F" "$HEAD" "$F" >"$FX/commits"
  run ms paths
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: the head of PR 5 is not among its commits (250+ commits, or the head moved)" ]
  # An octopus in which the constant changes (7 at its first parent C1, 8 at it): which parent
  # brought the 8 cannot be told (#575).
  printf '%s %s %s %s\n%s %s\n' "$HEAD" "$C1" "$B" b3b3b3b3b3b3b3b3b3b3b3b3b3b3b3b3b3b3b3b3 "$C1" "$F" >"$FX/commits"
  printf 'export const CACHE_SCHEMA_VERSION = 7;\n' >"$FX/file-$C1"
  run ms check --head "$HEAD"
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: PR 5 has an octopus merge abcdef123 that changes src/cache.ts on its first-parent chain, so whether its own commits set a version constant cannot be judged" ]
  for r in "$HEAD" "$C1"; do
    touch "$FX/file-fail-$r"
    run ms check --head "$HEAD"
    [ "$status" -eq 9 ]
    [ "$output" = "unverified: src/cache.ts could not be read at ${r:0:9}" ]
    rm "$FX/file-fail-$r"
  done
  # `git merge <the PR's branch>` on top of main, pushed to the branch: main is the first parent.
  printf '%s %s %s\n%s %s\n' "$HEAD" "$B" "$C1" "$C1" "$F" >"$FX/commits"
  run ms paths
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: PR 5 has a merge abcdef123 whose first parent is not one of its commits on its first-parent chain, so whether its own commits set a version constant cannot be judged" ]
  # A first commit that merges a sibling branch (or main, --no-ff) onto the fork point: neither
  # parent is the PR's, so it is a merge like any other, never unverified.
  printf '%s %s\n%s %s %s\n' "$HEAD" "$C1" "$C1" "$F" b3b3b3b3b3b3b3b3b3b3b3b3b3b3b3b3b3b3b3b3 >"$FX/commits"
  run ms paths
  [ "$status" -eq 0 ]
}

@test "version constants: an octopus that leaves the constant as its first parent had it is read like a merge (#575)" {
  hidden_chain 8
  # C1 bumped 7->8; the octopus merges main (8) and another branch, still 8: C1's bump is its own.
  printf '%s %s %s %s\n%s %s\n' "$HEAD" "$C1" "$B" b3b3b3b3b3b3b3b3b3b3b3b3b3b3b3b3b3b3b3b3 "$C1" "$F" >"$FX/commits"
  run ms paths
  [ "$status" -eq 0 ]
  [ "$output" = "src/cache.ts" ]
  run ms check --head "$HEAD"
  [ "$status" -eq 3 ]
  [[ "$output" == "stale: PR 5 sets version constant src/cache.ts to 8 (its own commits at abcdef123; a merge of main hides it from the diff) and main already has 8;"* ]]
  # C1 never set it: the octopus is a merge like any other, and the PR is clear.
  rm "$STATE/version-constants.stale"
  printf 'export const CACHE_SCHEMA_VERSION = 8;\n' >"$FX/file-$F"
  run ms check --head "$HEAD"
  [ "$status" -eq 0 ]
  [ "$output" = "clear: PR 5 touches no merge-sensitive path" ]
}

@test "version constants: paths --head walks a PR of 250+ commits from its head through the compare (#575)" {
  hidden_chain 8
  for i in $(seq 1 250); do printf '%040d %040d\n' "$i" "$((i - 1))"; done >"$FX/commits"
  # The full list, newest first as git would walk it: the hidden chain on top of 250 own commits.
  { printf '%s %s %s\n%s %040d\n' "$HEAD" "$C1" "$B" "$C1" 250; cat "$FX/commits"; } >"$FX/compare-commits"
  F=$(printf '%040d' 0)
  printf 'export const CACHE_SCHEMA_VERSION = 7;\n' >"$FX/file-$F"
  run ms paths --head "$HEAD"
  [ "$status" -eq 0 ]
  [ "$output" = "src/cache.ts" ]
  grep -q "^api repos/o/r/pulls/5 " "$FX/calls"
  : >"$FX/calls"
  run ms check --head "$HEAD"
  [ "$status" -eq 3 ]
  [[ "$output" == "stale: PR 5 sets version constant src/cache.ts to 8 (its own commits at abcdef123;"* ]]
  # The base branch the walk read is the one check judges against: read once (#582).
  [ "$(grep -c "^api repos/o/r/pulls/5 " "$FX/calls")" -eq 1 ]
  # A read failing after the walk prints its one unverified line, not the base it read.
  touch "$FX/file-fail-$HEAD"
  run ms check --head "$HEAD"
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: src/cache.ts could not be read at abcdef123" ]
  rm "$FX/file-fail-$HEAD"
  run merge
  [ "$status" -eq 11 ]
  run ! grep -q "pr merge" "$FX/calls"
  # An unreadable base branch is unverified too; a short --head is a usage error.
  touch "$FX/base-fail"
  run ms paths --head "$HEAD"
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: the base branch of PR 5 could not be read" ]
  run ms paths --head abc
  [ "$status" -eq 2 ]
}

# at REF N: cache.ts holds N at REF.
at() { printf 'export const CACHE_SCHEMA_VERSION = %s;\n' "$2" >"$FX/file-$1"; }

@test "dropped bump: a PR held stale that reverts its bump, or no longer sets it at the recorded value, is judged afresh; still setting it stays stale (#575)" {
  version_constants
  printf '5 src/cache.ts 8\n' >"$STATE/version-constants.stale"
  printf 'export const CACHE_SCHEMA_VERSION = 9;\n' >"$FX/main-file"
  # Its diff still sets the constant (to 9, main's): stale, take a value above both.
  printf 'src/cache.ts\texport const CACHE_SCHEMA_VERSION = 9;\n' >"$FX/added-5"
  printf 'export const CACHE_SCHEMA_VERSION = 9;\n' >"$FX/head-file"
  run ms check --head "$HEAD"
  [ "$status" -eq 3 ]
  [[ "$output" == "stale: PR 5 sets version constant src/cache.ts to 9 at abcdef123, recorded stale at 8 (main has 9)"* ]]
  touch "$FX/patch-fail-5"
  run ms check --head "$HEAD"
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: the patch of PR 5 could not be read" ]
  rm "$FX/patch-fail-5"
  # Reverted to the fork point's 7: no line of the diff sets it, so the entry goes, and it is clear.
  printf 'src/cache.ts\tconst x = 1;\n' >"$FX/added-5"
  printf 'export const CACHE_SCHEMA_VERSION = 7;\n' >"$FX/head-file"
  run ms check --head "$HEAD"
  [ "$status" -eq 0 ]
  [ "$output" = "clear: PR 5 touches src/cache.ts and its head contains main" ]
  [ ! -s "$STATE/version-constants.stale" ]
  # At the recorded value with main's (a bump a rebase dropped looks just like it): stays stale.
  printf '5 src/cache.ts 8\n' >"$STATE/version-constants.stale"
  printf 'export const CACHE_SCHEMA_VERSION = 8;\n' >"$FX/head-file"
  printf 'export const CACHE_SCHEMA_VERSION = 8;\n' >"$FX/main-file"
  run ms check --head "$HEAD"
  [ "$status" -eq 3 ]
  [ "$(cat "$STATE/version-constants.stale")" = "5 src/cache.ts 8" ]
}

@test "no patch: a constant's file GitHub lists without a patch is unverified, never read as setting nothing" {
  version_constants
  printf '5 src/cache.ts 8\n' >"$STATE/version-constants.stale"
  printf 'export const CACHE_SCHEMA_VERSION = 9;\n' >"$FX/main-file"
  printf 'export const CACHE_SCHEMA_VERSION = 9;\n' >"$FX/head-file"
  # The PR sets 9 in a file whose diff is too large for a patch: not a dropped bump.
  printf '\tsrc/cache.ts\n' >"$FX/added-5"
  run ms check --head "$HEAD"
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: GitHub lists src/cache.ts in PR 5 with no patch (a large diff), so whether the PR still sets the constant cannot be read" ]
  [ "$(cat "$STATE/version-constants.stale")" = "5 src/cache.ts 8" ]
  # With no entry, the usual checks cannot read its value either.
  rm "$STATE/version-constants.stale"
  run ms check --head "$HEAD"
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: GitHub lists src/cache.ts in PR 5 with no patch (a large diff), so whether it sets a version constant cannot be read" ]
  # An earlier open PR whose file has no patch: its value is unknown, so not clear.
  printf 'src/cache.ts\texport const CACHE_SCHEMA_VERSION = 10;\n' >"$FX/added-5"
  printf 'export const CACHE_SCHEMA_VERSION = 10;\n' >"$FX/head-file"
  printf '[{"number":4,"isDraft":false,"headRefName":"b4","files":[{"path":"src/cache.ts"}]}]' >"$FX/open.json"
  printf '\tsrc/cache.ts\n' >"$FX/added-4"
  run ms check --head "$HEAD"
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: GitHub lists src/cache.ts in earlier open PR #4 with no patch (a large diff), so whether it sets the constant cannot be read" ]
}

@test "dropped bump: set to main's value after merging main, or a merge resolved to main's, is not its own; one main outgrew later still is (#575)" {
  hidden_chain 8
  printf '5 src/cache.ts 8\n' >"$STATE/version-constants.stale"
  printf 'export const CACHE_SCHEMA_VERSION = 9;\n' >"$FX/main-file"
  at "$B" 9
  # The merge of main (9) into C1 (8) resolved to 9: the PR took main's value.
  printf 'export const CACHE_SCHEMA_VERSION = 9;\n' >"$FX/head-file"
  run ms paths
  [ "$status" -eq 0 ]
  [ "$output" = "src/cache.ts" ]
  run ms check --head "$HEAD"
  [ "$status" -eq 0 ]
  [ "$output" = "clear: PR 5 touches src/cache.ts and its head contains main" ]
  [ ! -s "$STATE/version-constants.stale" ]
  run ms paths
  [ -z "$output" ]
  touch "$FX/file-fail-$B"
  run ms paths
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: src/cache.ts could not be read at b0b0b0b0b" ]
  rm "$FX/file-fail-$B"
  # The merge M1 kept C1's 8; the PR's own commit after it (the head) sets main's 9.
  M1=e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1e1
  printf '%s %s\n%s %s %s\n%s %s\n' "$HEAD" "$M1" "$M1" "$C1" "$B" "$C1" "$F" >"$FX/commits"
  at "$M1" 8
  printf '5 src/cache.ts 8\n' >"$STATE/version-constants.stale"
  run ms check --head "$HEAD"
  [ "$status" -eq 0 ]
  [ ! -s "$STATE/version-constants.stale" ]
  touch "$FX/file-fail-$B"
  run ms check --head "$HEAD"
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: src/cache.ts could not be read at b0b0b0b0b" ]
  rm "$FX/file-fail-$B"
  # C1's 8 merged with a main at 8 (both bumped), then main went to 9 and was merged again, git
  # taking it unasked: C1's bump is still its own, held at the head's 9.
  B2=b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2
  printf '%s %s %s\n%s %s %s\n%s %s\n' "$HEAD" "$M1" "$B2" "$M1" "$C1" "$B" "$C1" "$F" >"$FX/commits"
  at "$B" 8; at "$B2" 9
  printf '5 src/cache.ts 8\n' >"$STATE/version-constants.stale"
  run ms check --head "$HEAD"
  [ "$status" -eq 3 ]
  [ "$output" = "stale: PR 5 sets version constant src/cache.ts to 9 (its own commits at abcdef123; a merge of main hides it from the diff) and main already has 9; take the next value, merge main in and wait for a green run" ]
  [ "$(cat "$STATE/version-constants.stale")" = "5 src/cache.ts 9" ]
}

@test "version-constants.stale stays three fields for older readers; the rival lives in the sidecar (#573)" {
  version_constants
  printf 'src/cache.ts\texport const CACHE_SCHEMA_VERSION = 8;\n' >"$FX/added-4"
  jq -s . <(open_pr 4 false src/cache.ts) <(open_pr 5 false src/cache.ts) >"$FX/open.json"
  printf '6 src/cache.ts 8\n' >"$STATE/version-constants.stale"
  run ms check --head "$HEAD"
  [ "$status" -eq 3 ]
  # What a reader of three fields gets: every value is the value, nothing more; it matches its PR
  # against the first field, which the `#rivals-end` line never equals (#582).
  while read -r p f v; do [[ "$p" == \#* || "$v" =~ ^[0-9]+$ ]]; done <"$STATE/version-constants.stale"
  [ "$(cat "$STATE/version-constants.stale")" = "$(printf '6 src/cache.ts 8\n5 src/cache.ts 8\n#rivals-end')" ]
  [ "$(cat "$STATE/version-constants.rivals")" = "5 src/cache.ts 8 4" ]
  # An older writer drops PR 5's entry by its three fields and leaves the sidecar line: an orphan
  # names no entry, so it is never swept or used, and the next write drops it.
  awk '!($1 == 5)' "$STATE/version-constants.stale" >"$STATE/s.tmp"; mv "$STATE/s.tmp" "$STATE/version-constants.stale"
  [ "$(cat "$STATE/version-constants.stale")" = "$(printf '6 src/cache.ts 8\n#rivals-end')" ]
  printf '5 src/cache.ts 9\n' >>"$STATE/version-constants.stale"
  printf 'export const CACHE_SCHEMA_VERSION = 9;\n' >"$FX/head-file"
  : >"$FX/calls"
  run ms check --head "$HEAD"
  run ! grep -q graphql "$FX/calls"
  printf 'src/cache.ts\texport const CACHE_SCHEMA_VERSION = 10;\n' >"$FX/added-5"
  printf 'export const CACHE_SCHEMA_VERSION = 10;\n' >"$FX/head-file"
  run ms check --head "$HEAD"
  [ "$status" -eq 0 ]
  [ "$(cat "$STATE/version-constants.stale")" = "6 src/cache.ts 8" ]
  [ ! -s "$STATE/version-constants.rivals" ]
}

@test "an orphaned sidecar line never comes back into force when an older copy re-adds its entry (#582)" {
  version_constants
  printf 'export const CACHE_SCHEMA_VERSION = 8;\n' >"$FX/head-file"
  jq -n '{data: {repository: {p4: {number: 4, state: "CLOSED"}}}}' >"$FX/graphql.json"
  # This version wrote PR 5's entry with rival #4; an older copy dropped it, then recorded the same
  # three fields again with no rival (the base had 8), appending below the `#rivals-end` line.
  printf '6 src/cache.ts 8\n#rivals-end\n5 src/cache.ts 8\n' >"$STATE/version-constants.stale"
  printf '5 src/cache.ts 8 4\n' >"$STATE/version-constants.rivals"
  run ms check --head "$HEAD"
  # #4 closed unmerged, but the entry the older copy wrote is not #4's: no sweep, still held.
  [ "$status" -eq 3 ]
  [[ "$output" == "stale: PR 5 sets version constant src/cache.ts to 8 at abcdef123, recorded stale at 8"* ]]
  run ! grep -q graphql "$FX/calls"
  # Above the line, the same sidecar line is the entry's rival: swept, and the PR judged afresh.
  printf '5 src/cache.ts 8\n6 src/cache.ts 8\n#rivals-end\n' >"$STATE/version-constants.stale"
  run ms check --head "$HEAD"
  grep -q graphql "$FX/calls"
  [ "$(cat "$STATE/version-constants.stale")" = "6 src/cache.ts 8" ]
  [ ! -s "$STATE/version-constants.rivals" ]
  # A stale file with no `#` line (the #573 version's) attaches the sidecar to every entry.
  printf '5 src/cache.ts 8\n' >"$STATE/version-constants.stale"
  printf '5 src/cache.ts 8 4\n' >"$STATE/version-constants.rivals"
  : >"$FX/calls"
  run ms check --head "$HEAD"
  grep -q graphql "$FX/calls"
  [ ! -s "$STATE/version-constants.stale" ]
}

@test "sweep: an entry whose rival closed unmerged is dropped and the PR released; merged, open or unreadable keeps it (#555)" {
  version_constants
  printf '5 src/cache.ts 8 4\n5 other.ts 3 7\n6 src/cache.ts 8 4\n' >"$STATE/version-constants.stale"
  printf 'export const CACHE_SCHEMA_VERSION = 8;\n' >"$FX/head-file"
  kept=$(cat "$STATE/version-constants.stale")
  for s in MERGED OPEN; do
    jq -n --arg s "$s" '{data: {repository: {p4: {number: 4, state: $s}, p7: {number: 7, state: "OPEN"}}}}' >"$FX/graphql.json"
    run ms check --head "$HEAD"
    [ "$status" -eq 3 ]
    [[ "$output" == "stale: PR 5 sets version constant src/cache.ts to 8 at abcdef123, recorded stale at 8"* ]]
    [ "$(cat "$STATE/version-constants.stale")" = "$kept" ]
  done
  # One batched read names every rival of PR 5's entries, and only those.
  [ "$(grep -c '^api graphql' "$FX/calls")" -eq 2 ]
  grep -q 'p4: pullRequest(number: 4) { number state } p7: pullRequest(number: 7)' "$FX/calls"
  # The read fails: every entry stays (fail safe).
  jq -n '{data: {repository: {p4: {number: 4, state: "CLOSED"}, p7: {number: 7, state: "OPEN"}}}}' >"$FX/graphql.json"
  touch "$FX/graphql-fail"
  run ms check --head "$HEAD"
  [ "$status" -eq 3 ]
  [ "$(cat "$STATE/version-constants.stale")" = "$kept" ]
  rm "$FX/graphql-fail"
  # The lock cannot be taken: a warning, every entry stays.
  mkdir "$STATE/version-constants.stale.lock"
  run ms check --head "$HEAD"
  [ "$status" -eq 3 ]
  [[ "$output" == *"warning: could not sweep PR 5's entries in $STATE/version-constants.stale"* ]]
  rmdir "$STATE/version-constants.stale.lock"
  # #4 closed unmerged: PR 5's entry naming it goes, its others and PR 6's stay, and PR 5 is
  # judged afresh: its 8 is above main's 7 and no earlier open PR has it.
  run ms check --head "$HEAD"
  [ "$status" -eq 0 ]
  [ "$output" = "clear: PR 5 touches src/cache.ts and its head contains main" ]
  # The legacy 4-field lines are split on this write: three fields stay, the rivals go aside.
  [ "$(cat "$STATE/version-constants.stale")" = "$(printf '5 other.ts 3\n6 src/cache.ts 8\n#rivals-end')" ]
  [ "$(cat "$STATE/version-constants.rivals")" = "$(printf '5 other.ts 3 7\n6 src/cache.ts 8 4')" ]
  # Entries with no rival (the base had the value) are never swept and cost no read.
  printf '5 src/cache.ts 8\n' >"$STATE/version-constants.stale"
  : >"$FX/calls"
  run ms check --head "$HEAD"
  [ "$status" -eq 3 ]
  run ! grep -q graphql "$FX/calls"
}

# A local origin where main and the PR branch each add a key to the same catalog, in different
# places: git merges them cleanly; the check command decides.
catalog_repos() {
  git init -q --bare -b main "$BATS_TEST_TMPDIR/origin.git"
  git clone -q "$BATS_TEST_TMPDIR/origin.git" "$BATS_TEST_TMPDIR/seed" 2>/dev/null
  printf '[versions]\na = "1"\nb = "1"\nc = "1"\nd = "1"\n' >"$BATS_TEST_TMPDIR/seed/libs.toml"
  git -C "$BATS_TEST_TMPDIR/seed" add libs.toml
  git -C "$BATS_TEST_TMPDIR/seed" commit -qm init
  git -C "$BATS_TEST_TMPDIR/seed" push -q origin HEAD:main
  git -C "$BATS_TEST_TMPDIR/seed" switch -q -c pr
  sed -i.bak 's/^a = "1"/a = "1"\nx = "2"/' "$BATS_TEST_TMPDIR/seed/libs.toml"
  git -C "$BATS_TEST_TMPDIR/seed" commit -qam "pr adds x"
  git -C "$BATS_TEST_TMPDIR/seed" push -q origin pr
  git -C "$BATS_TEST_TMPDIR/seed" rev-parse HEAD >"$FX/head"
  git -C "$BATS_TEST_TMPDIR/seed" switch -q main
  sed -i.bak "s/^d = \"1\"/d = \"1\"\n${1:-y} = \"3\"/" "$BATS_TEST_TMPDIR/seed/libs.toml"
  git -C "$BATS_TEST_TMPDIR/seed" commit -qam "main adds a key"
  git -C "$BATS_TEST_TMPDIR/seed" push -q origin main
  git clone -q "$BATS_TEST_TMPDIR/origin.git" "$BATS_TEST_TMPDIR/checkout" 2>/dev/null
  HEAD=$(cat "$FX/head")
  echo 1 >"$FX/behind"
  printf 'libs.toml\n' >"$FX/files"
  export ORCHESTRATE_MERGE_SENSITIVE="libs.toml"
}
# Fails when a key is declared twice, as Gradle does for a duplicate TOML key.
DUPCHECK='! sed -n "s/ =.*//p" libs.toml | sort | uniq -d | grep .'

@test "merge-result check: a clean merge that passes the check is clear" {
  catalog_repos y
  run ms check --head "$HEAD" --worktree "$BATS_TEST_TMPDIR/checkout" --check-cmd "$DUPCHECK"
  [ "$status" -eq 0 ]
  [[ "$output" == *"but the merge-result check passed"* ]]
  [ -z "$(git -C "$BATS_TEST_TMPDIR/checkout" worktree list | awk 'NR > 1')" ]
  [ "$(git -C "$BATS_TEST_TMPDIR/checkout" status --porcelain)" = "" ]
}

@test "merge-result check: a clean merge with a duplicate key is stale" {
  catalog_repos x
  run ms check --head "$HEAD" --worktree "$BATS_TEST_TMPDIR/checkout" --check-cmd "$DUPCHECK"
  [ "$status" -eq 3 ]
  [[ "$output" == *"and the merge-result check failed"* ]]
  [ -z "$(git -C "$BATS_TEST_TMPDIR/checkout" worktree list | awk 'NR > 1')" ]
}

@test "merge-result check: --worktree without --check-cmd is a usage error" {
  run ms check --head "$HEAD" --worktree "$BATS_TEST_TMPDIR"
  [ "$status" -eq 2 ]
}

@test "pr-merge: no patterns, the merge goes ahead and nothing extra is read" {
  run merge
  [ "$status" -eq 0 ]
  [[ "$output" == "merged 5 feedface" ]]
  ! grep -q "pulls/5/files" "$FX/calls"
}

@test "pr-merge: stale on a sensitive path refuses with exit 11, merges nothing, frees the lock" {
  export ORCHESTRATE_MERGE_SENSITIVE="src/"
  echo 3 >"$FX/behind"
  run merge
  [ "$status" -eq 11 ]
  [[ "$output" == stale:* ]]
  run ! grep -q "pr merge" "$FX/calls"
  [ -z "$(ls "$STATE/locks")" ]
  grep -q "refused stale: PR 5 touches merge-sensitive src/" "$STATE/merges.log"
}

@test "pr-merge: up to date on a sensitive path merges and frees the lock" {
  export ORCHESTRATE_MERGE_SENSITIVE="src/"
  run merge
  [ "$status" -eq 0 ]
  grep -q "pr merge" "$FX/calls"
  [ -z "$(ls "$STATE/locks")" ]
  grep -q "sensitive clear: PR 5 touches src/" "$STATE/merges.log"
}

@test "pr-merge: another PR holding the path lock is busy (exit 12); an expired lock is taken over" {
  export ORCHESTRATE_MERGE_SENSITIVE="src/"
  d="$STATE/locks/sensitive-$(printf '%s' 'src/' | cksum | cut -d' ' -f1)"
  mkdir -p "$d"; echo 7 >"$d/pr"; echo $((ORCHESTRATE_NOW - 60)) >"$d/at"
  run merge
  [ "$status" -eq 12 ]
  [[ "$output" == "busy: PR 7 is merging over merge-sensitive path src/"* ]]
  run ! grep -q "pr merge" "$FX/calls"
  [ "$(cat "$d/pr")" = 7 ]
  echo $((ORCHESTRATE_NOW - 901)) >"$d/at"
  run merge
  [ "$status" -eq 0 ]
  [ ! -d "$d" ]
}

@test "pr-merge: a lock caught mid-write (no at) is busy, never expired; a TTL-old one is reclaimed (#525)" {
  export ORCHESTRATE_MERGE_SENSITIVE="src/"
  d="$STATE/locks/sensitive-$(printf '%s' 'src/' | cksum | cut -d' ' -f1)"
  mkdir -p "$d"; echo 7 >"$d/pr"   # pr written, at not yet
  run merge
  [ "$status" -eq 12 ]
  [[ "$output" == "busy: PR 7 is merging over merge-sensitive path src/ (lock being written)"* ]]
  run ! grep -q "pr merge" "$FX/calls"
  [ "$(cat "$d/pr")" = 7 ]
  [ ! -e "$d/at" ]
  # The same dir, its writer long gone: older than the TTL by its own mtime, so it is broken.
  touch -t 200001010000 "$d"
  run merge
  [ "$status" -eq 0 ]
  grep -q "pr merge" "$FX/calls"
  [ ! -d "$d" ]
}

@test "pr-merge: a live lock whose time cannot be formatted is still busy, never broken (#525)" {
  export ORCHESTRATE_MERGE_SENSITIVE="src/"
  d="$STATE/locks/sensitive-$(printf '%s' 'src/' | cksum | cut -d' ' -f1)"
  mkdir -p "$d"; echo 7 >"$d/pr"; echo 99999999999999999 >"$d/at"
  run merge
  [ "$status" -eq 12 ]
  [ "$output" = "busy: PR 7 is merging over merge-sensitive path src/ (lock since epoch 99999999999999999); try again after it" ]
  run ! grep -q "pr merge" "$FX/calls"
  [ "$(cat "$d/pr")" = 7 ]
}

@test "pr-merge: an expired lock is judged only under the guard; a run that cannot take it is busy (#525)" {
  export ORCHESTRATE_MERGE_SENSITIVE="src/" ORCHESTRATE_SENSITIVE_LOCK_WAIT=1
  d="$STATE/locks/sensitive-$(printf '%s' 'src/' | cksum | cut -d' ' -f1)"
  mkdir -p "$d"; echo 7 >"$d/pr"; echo $((ORCHESTRATE_NOW - 901)) >"$d/at"
  perl -MFcntl=:flock -e 'open(my $f, ">>", $ARGV[0]) or die; flock($f, LOCK_EX) or die;
    open(my $h, ">", $ARGV[1]) or die; close $h; sleep 30' "$STATE/sensitive.flock" "$FX/held" 3>&- &
  holder=$!
  for _ in $(seq 1 50); do [ -e "$FX/held" ] && break; sleep 0.1; done
  [ -e "$FX/held" ]
  run merge
  kill "$holder" 2>/dev/null || true; wait "$holder" 2>/dev/null || true
  [ "$status" -eq 12 ]
  [[ "$output" == "busy: another run is taking or releasing a merge-sensitive lock"* ]]
  [[ "$output" != *"left to expire"* ]] # it took no lock: no second wait, no release warning
  run ! grep -q "pr merge" "$FX/calls"
  [ "$(cat "$d/pr")" = 7 ]
  # The guard free again (its holder gone): the dead run's expired lock is reclaimed.
  run merge
  [ "$status" -eq 0 ]
  [ ! -d "$d" ]
}

@test "pr-merge: two runs that both find the same expired lock: exactly one takes it (#525)" {
  export ORCHESTRATE_MERGE_SENSITIVE="src/"
  d="$STATE/locks/sensitive-$(printf '%s' 'src/' | cksum | cut -d' ' -f1)"
  mkdir -p "$d"; echo 7 >"$d/pr"; echo $((ORCHESTRATE_NOW - 901)) >"$d/at"
  # gh for PRs 5 and 6; PR 5's merge waits for $FX/go, so it still holds the lock when 6 tries.
  cat >"$BATS_TEST_TMPDIR/bin/gh" <<'STUB'
#!/usr/bin/env bash
all="$*"
echo "$all" >>"$FX/calls"
case "$all" in
  "api --paginate repos/o/r/pulls/"*"/files"*) cat "$FX/files" ;;
  "api repos/o/r/pulls/"*) echo main ;;
  "api repos/o/r/compare/main..."*) cat "$FX/behind" ;;
  "pr view"*) if [ -f "$FX/merged-$3" ]; then echo '{"state":"MERGED","mergeCommit":{"oid":"feedface"}}';
    else jq -n --arg h "$(cat "$FX/head")" '{state: "OPEN", isDraft: false, isCrossRepository: false,
      headRefOid: $h, author: {login: "me"}, mergeable: "MERGEABLE", autoMergeRequest: null}'; fi ;;
  "pr merge"*) if [ "$3" = 5 ]; then for _ in $(seq 1 200); do [ -e "$FX/go" ] && break; sleep 0.1; done; fi
    echo MERGED >"$FX/merged-$3" ;;
  *) echo "unexpected gh call: $all" >&2; exit 9 ;;
esac
STUB
  # rm of a lock: the first caller (PR 5, having judged the lock expired) waits up to 2 s for a
  # second caller, so both judge the same expired lock before either removes it.
  cat >"$BATS_TEST_TMPDIR/bin/rm" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *"/locks/sensitive-"*)
    if mkdir "$FX/rm-first" 2>/dev/null; then
      for _ in $(seq 1 20); do [ -e "$FX/rm-second" ] && break; sleep 0.1; done
    else : >"$FX/rm-second"; fi ;;
esac
exec /bin/rm "$@"
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/gh" "$BATS_TEST_TMPDIR/bin/rm"
  merge >"$FX/out5" 2>&1 3>&- &
  first=$!
  for _ in $(seq 1 50); do [ -d "$FX/rm-first" ] && break; sleep 0.1; done
  [ -d "$FX/rm-first" ]
  run env ORCHESTRATE_DIRECT_MERGE=1 "$SCRIPTS/pr-merge.sh" --repo o/r --pr 6 --head "${HEAD:0:9}" --evidence test
  touch "$FX/go"
  rc5=0; wait "$first" || rc5=$?
  [ "$status" -eq 12 ] || { echo "PR 6: exit $status: $output"; return 1; }
  [[ "$output" == "busy: PR 5 is merging over merge-sensitive path src/"* ]]
  [ "$rc5" -eq 0 ] || { echo "PR 5: exit $rc5: $(cat "$FX/out5")"; return 1; }
  [ "$(grep -c "^pr merge" "$FX/calls")" -eq 1 ]
  grep -q "^pr merge 5" "$FX/calls"
  [ ! -d "$d" ]
}

@test "pr-merge: the merge-result check lets a behind PR merge without a refresh" {
  catalog_repos y
  run merge --worktree "$BATS_TEST_TMPDIR/checkout" --merge-check "$DUPCHECK"
  [ "$status" -eq 0 ]
  grep -q "pr merge" "$FX/calls"
  rm -f "$FX/merged"; : >"$FX/calls"
  run merge
  [ "$status" -eq 11 ]
}

@test "merge-queue: a stale refusal leaves the item waiting; the next pass merges main in and pushes again" {
  # The real merge-queue.sh, with a pr-merge.sh stub (ORCHESTRATE_SCRIPTS_DIR, #233) that answers
  # with the exit code in $FX/pm-rc.
  S="$BATS_TEST_TMPDIR/s"; mkdir -p "$S"
  export ORCHESTRATE_SCRIPTS_DIR="$S"
  printf '#!/usr/bin/env bash\necho "$*" >>"$FX/pm-calls"\nexit "$(cat "$FX/pm-rc")"\n' >"$S/pr-merge.sh"
  chmod +x "$S/pr-merge.sh"
  cat >"$BATS_TEST_TMPDIR/bin/gh" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  "api repos/o/r") echo '{"default_branch":"main"}' ;;
  "pr list"*"--state open"*) jq -n --arg h "$(git -C "$BATS_TEST_TMPDIR/origin.git" rev-parse refs/heads/pr)" '[{number: 5, headRefOid: $h}]' ;;
  "pr view"*) echo '{"state":"OPEN"}' ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
STUB
  catalog_repos y
  git -C "$BATS_TEST_TMPDIR/checkout" switch -q pr
  export ORCHESTRATE_DIRECT_MERGE=1
  echo body >"$BATS_TEST_TMPDIR/body.md"
  "$SCRIPTS/merge-queue.sh" add --repo o/r --id q1 --worktree "$BATS_TEST_TMPDIR/checkout" --branch pr \
    --title t --body-file "$BATS_TEST_TMPDIR/body.md"
  echo 11 >"$FX/pm-rc"
  run "$SCRIPTS/merge-queue.sh" run-once --repo o/r
  [ "$status" -eq 0 ]
  [[ "$output" == *"q1: waiting (base moved past a merge-sensitive path"* ]]
  first=$(git -C "$BATS_TEST_TMPDIR/origin.git" rev-parse refs/heads/pr)
  # main moves again; the next pass must not resume at the stale head.
  git -C "$BATS_TEST_TMPDIR/seed" switch -q main
  echo more >"$BATS_TEST_TMPDIR/seed/other.txt"
  git -C "$BATS_TEST_TMPDIR/seed" add other.txt
  git -C "$BATS_TEST_TMPDIR/seed" commit -qm "main moves"
  git -C "$BATS_TEST_TMPDIR/seed" push -q origin main
  echo 0 >"$FX/pm-rc"
  run "$SCRIPTS/merge-queue.sh" run-once --repo o/r
  [ "$status" -eq 0 ]
  [[ "$output" == *"q1: merged"* ]]
  second=$(git -C "$BATS_TEST_TMPDIR/origin.git" rev-parse refs/heads/pr)
  [ "$first" != "$second" ]
  git -C "$BATS_TEST_TMPDIR/origin.git" merge-base --is-ancestor refs/heads/main refs/heads/pr
  [ "$(wc -l <"$FX/pm-calls")" -eq 2 ]
}

@test "merge-queue: a busy refusal leaves the item waiting" {
  grep -q '12) set_outcome "$qid" waiting "another merge holds a merge-sensitive path lock"' "$SCRIPTS/merge-queue.sh"
}

# const_repos: a local origin whose main has c.txt `V=7`, and clones a and b, each on its own
# branch bumping V to 8 (and adding a file of its own). CACHE-style constant V is configured.
const_repos() {
  git init -q --bare -b main "$BATS_TEST_TMPDIR/origin.git"
  git clone -q "$BATS_TEST_TMPDIR/origin.git" "$BATS_TEST_TMPDIR/seed" 2>/dev/null
  printf 'x\nV=7\n' >"$BATS_TEST_TMPDIR/seed/c.txt"
  git -C "$BATS_TEST_TMPDIR/seed" add c.txt
  git -C "$BATS_TEST_TMPDIR/seed" commit -qm init
  git -C "$BATS_TEST_TMPDIR/seed" push -q origin HEAD:main
  for b in a b; do
    git clone -q "$BATS_TEST_TMPDIR/origin.git" "$BATS_TEST_TMPDIR/$b" 2>/dev/null
    git -C "$BATS_TEST_TMPDIR/$b" switch -q -c "$b"
    printf 'x\nV=8\n' >"$BATS_TEST_TMPDIR/$b/c.txt"
    echo "$b" >"$BATS_TEST_TMPDIR/$b/$b.txt"
    git -C "$BATS_TEST_TMPDIR/$b" add -A
    git -C "$BATS_TEST_TMPDIR/$b" commit -qm "$b bumps V"
  done
  mkdir -p "$STATE"
  echo 'c.txt ^V=([0-9]+)$' >"$STATE/version-constants"
  echo '[]' >"$FX/open.json"
}
msc() { "$SCRIPTS/merge-sensitive.sh" constants --repo o/r --base main "$@"; }

@test "constants: judged on the worktree before any base merge; recorded with a PR, not without (#449)" {
  const_repos
  # A value above main's with no rival: clear. A diff that does not touch the file reads nothing.
  run msc --worktree "$BATS_TEST_TMPDIR/a" --pr 4
  [ "$status" -eq 0 ]
  [ "$output" = "clear: PR 4 sets no version constant that main or an earlier open PR has" ]
  grep -q -- "pr list --repo o/r --state open --base main" "$FX/calls"
  rm "$FX/calls"
  git -C "$BATS_TEST_TMPDIR/seed" switch -q -c other
  run msc --worktree "$BATS_TEST_TMPDIR/seed"
  [ "$status" -eq 0 ]
  [ "$output" = "clear: the branch of $BATS_TEST_TMPDIR/seed touches no version constant's file" ]
  [ ! -f "$FX/calls" ]
  # main takes 8 (a merged): b, not yet merged with main, is stale; with no PR nothing is recorded.
  git -C "$BATS_TEST_TMPDIR/a" push -q origin HEAD:main
  git -C "$BATS_TEST_TMPDIR/b" fetch -q origin
  run msc --worktree "$BATS_TEST_TMPDIR/b"
  [ "$status" -eq 3 ]
  [ "$output" = "stale: the branch of $BATS_TEST_TMPDIR/b sets version constant c.txt to 8 (V=8) and main already has 8; take the next value, merge main in and wait for a green run" ]
  [ ! -f "$STATE/version-constants.stale" ]
  run msc --worktree "$BATS_TEST_TMPDIR/b" --pr 5
  [ "$status" -eq 3 ]
  [[ "$output" == "stale: PR 5 sets version constant c.txt to 8 (V=8) and main already has 8;"* ]]
  [ "$(cat "$STATE/version-constants.stale")" = "5 c.txt 8" ]
  # Main merged in by hand: the diff no longer shows c.txt, the recorded entry still holds it.
  git -C "$BATS_TEST_TMPDIR/b" -c user.email=t@example.com -c user.name=t merge -q --no-edit origin/main
  run msc --worktree "$BATS_TEST_TMPDIR/b" --pr 5
  [ "$status" -eq 3 ]
  [[ "$output" == "stale: PR 5 sets version constant c.txt to 8 at "*", recorded stale at 8 (main has 8);"* ]]
  # The lane takes 10, above the record and main: clear, and the entry goes.
  printf 'x\nV=10\n' >"$BATS_TEST_TMPDIR/b/c.txt"
  git -C "$BATS_TEST_TMPDIR/b" -c user.email=t@example.com -c user.name=t commit -qam "b takes 10"
  run msc --worktree "$BATS_TEST_TMPDIR/b" --pr 5
  [ "$status" -eq 0 ]
  [ ! -s "$STATE/version-constants.stale" ]
}

@test "constants: an earlier open PR with the same value holds it; no worktree diff is unverified (#449)" {
  const_repos
  printf 'c.txt\tV=8\n' >"$FX/added-4"
  echo '[{"number":4,"isDraft":false,"files":[{"path":"c.txt"}]},{"number":6,"isDraft":false,"files":[{"path":"c.txt"}]}]' >"$FX/open.json"
  run msc --worktree "$BATS_TEST_TMPDIR/b" --pr 5
  [ "$status" -eq 3 ]
  [ "$output" = "stale: PR 5 sets version constant c.txt to 8 (V=8), which earlier open PR #4 sets to 8; after #4 merges, take the next value" ]
  run grep -c "pulls/6/files" "$FX/calls"
  [ "$output" = 0 ]
  # No PR yet: every open PR counts as earlier.
  printf 'c.txt\tV=9\n' >"$FX/added-6"
  run msc --worktree "$BATS_TEST_TMPDIR/b"
  [ "$status" -eq 3 ]
  [[ "$output" == *"which earlier open PR #4 sets to 8;"* ]]
  run msc --worktree "$BATS_TEST_TMPDIR/nowhere"
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: could not diff HEAD against its merge-base with origin/main in $BATS_TEST_TMPDIR/nowhere" ]
  run msc --worktree "$BATS_TEST_TMPDIR/b" --head abcdef1
  [ "$status" -eq 2 ]
}

@test "constants: the branch's own open PR is not a rival, another PR's equal value still is (#449)" {
  const_repos
  printf 'c.txt\tV=8\n' >"$FX/added-5"
  echo '[{"number":5,"isDraft":false,"headRefName":"b","files":[{"path":"c.txt"}]}]' >"$FX/open.json"
  run msc --worktree "$BATS_TEST_TMPDIR/b"
  [ "$status" -eq 0 ]
  [ "$output" = "clear: the branch of $BATS_TEST_TMPDIR/b sets no version constant that main or an earlier open PR has" ]
  echo '[{"number":5,"isDraft":false,"headRefName":"b","files":[{"path":"c.txt"}]},{"number":6,"isDraft":false,"headRefName":"x","files":[{"path":"c.txt"}]}]' >"$FX/open.json"
  printf 'c.txt\tV=8\n' >"$FX/added-6"
  run msc --worktree "$BATS_TEST_TMPDIR/b"
  [ "$status" -eq 3 ]
  [[ "$output" == *"which earlier open PR #6 sets to 8;"* ]]
}

@test "constants: a bump hidden by the lane's own merge of main before any check is still stale; a branch that never set it is clear (#554)" {
  const_repos
  git -C "$BATS_TEST_TMPDIR/a" push -q origin HEAD:main
  git -C "$BATS_TEST_TMPDIR/b" fetch -q origin
  git -C "$BATS_TEST_TMPDIR/b" -c user.email=t@example.com -c user.name=t merge -q --no-edit origin/main
  # Both made the same edit: the merge is clean and the diff no longer shows c.txt.
  [ "$(git -C "$BATS_TEST_TMPDIR/b" diff --name-only origin/main HEAD)" = "b.txt" ]
  run msc --worktree "$BATS_TEST_TMPDIR/b" --pr 5
  [ "$status" -eq 3 ]
  [ "$output" = "stale: PR 5 sets version constant c.txt to 8 (its own commits at $(git -C "$BATS_TEST_TMPDIR/b" rev-parse --short=9 HEAD); a merge of main hides it from the diff) and main already has 8; take the next value, merge main in and wait for a green run" ]
  [ "$(cat "$STATE/version-constants.stale")" = "5 c.txt 8" ]
  # The lane takes 9 after the merge: above the record and main, clear.
  printf 'x\nV=9\n' >"$BATS_TEST_TMPDIR/b/c.txt"
  git -C "$BATS_TEST_TMPDIR/b" -c user.email=t@example.com -c user.name=t commit -qam "b takes 9"
  run msc --worktree "$BATS_TEST_TMPDIR/b" --pr 5
  [ "$status" -eq 0 ]
  [ ! -s "$STATE/version-constants.stale" ]
  # A branch that never touched V, with main (and its bump) merged in: clear, nothing read.
  git -C "$BATS_TEST_TMPDIR/seed" switch -q -c other
  echo o >"$BATS_TEST_TMPDIR/seed/o.txt"
  git -C "$BATS_TEST_TMPDIR/seed" add o.txt
  git -C "$BATS_TEST_TMPDIR/seed" -c user.email=t@example.com -c user.name=t commit -qm "other"
  git -C "$BATS_TEST_TMPDIR/seed" fetch -q origin
  git -C "$BATS_TEST_TMPDIR/seed" -c user.email=t@example.com -c user.name=t merge -q --no-edit origin/main
  rm -f "$FX/calls"
  run msc --worktree "$BATS_TEST_TMPDIR/seed" --pr 6
  [ "$status" -eq 0 ]
  [ "$output" = "clear: PR 6 touches no version constant's file" ]
  [ ! -f "$FX/calls" ]
}

@test "constants: commits of HEAD that git cannot list are unverified, never clear (#554)" {
  const_repos
  real=$(command -v git)
  printf '#!/usr/bin/env bash\nfor a; do [ "$a" != rev-list ] || exit 128; done\nexec %q "$@"\n' "$real" >"$BATS_TEST_TMPDIR/bin/git"
  chmod +x "$BATS_TEST_TMPDIR/bin/git"
  run msc --worktree "$BATS_TEST_TMPDIR/b" --pr 5
  [ "$status" -eq 9 ]
  [ "$output" = "unverified: could not list the commits of HEAD in $BATS_TEST_TMPDIR/b" ]
}

@test "stale writes: a lock that cannot be opened or taken, or a state dir that cannot be written, warns and keeps the verdict (#449)" {
  const_repos
  git -C "$BATS_TEST_TMPDIR/a" push -q origin HEAD:main
  git -C "$BATS_TEST_TMPDIR/b" fetch -q origin
  # record: the lock path is a directory.
  mkdir "$STATE/version-constants.stale.lock"
  run msc --worktree "$BATS_TEST_TMPDIR/b" --pr 5
  [ "$status" -eq 3 ]
  [[ "$output" == *"warning: could not record PR 5 in $STATE/version-constants.stale"* ]]
  [ ! -f "$STATE/version-constants.stale" ]
  # forget: an entry the head's value has outgrown cannot be dropped.
  printf '5 c.txt 8\n' >"$STATE/version-constants.stale"
  printf 'x\nV=10\n' >"$BATS_TEST_TMPDIR/b/c.txt"
  git -C "$BATS_TEST_TMPDIR/b" -c user.email=t@example.com -c user.name=t commit -qam "b takes 10"
  run msc --worktree "$BATS_TEST_TMPDIR/b" --pr 5
  [ "$status" -eq 0 ]
  [[ "$output" == *"warning: could not drop PR 5 from $STATE/version-constants.stale"* ]]
  [ "$(cat "$STATE/version-constants.stale")" = "5 c.txt 8" ]
  rmdir "$STATE/version-constants.stale.lock"
  # A lock held elsewhere: given up on after MERGE_SENSITIVE_LOCK_WAIT seconds.
  printf 'x\nV=8\n' >"$BATS_TEST_TMPDIR/b/c.txt"
  git -C "$BATS_TEST_TMPDIR/b" -c user.email=t@example.com -c user.name=t commit -qam "b back to 8"
  : >"$STATE/version-constants.stale"
  MERGE_SENSITIVE_LOCK_WAIT=1 run perl -MFcntl=:flock -e 'open(F, ">>", shift) or exit 7; flock(F, LOCK_EX) or exit 7; exit(system(@ARGV) >> 8)' \
    "$STATE/version-constants.stale.lock" "$SCRIPTS/merge-sensitive.sh" constants --repo o/r --base main --worktree "$BATS_TEST_TMPDIR/b" --pr 5
  [ "$status" -eq 3 ]
  [[ "$output" == *"warning: could not record PR 5"* ]]
  # The temp file cannot be written: nothing is replaced.
  : >"$STATE/version-constants.stale"
  chmod 500 "$STATE"
  run msc --worktree "$BATS_TEST_TMPDIR/b" --pr 5
  chmod 700 "$STATE"
  [ "$status" -eq 3 ]
  [[ "$output" == *"warning: could not record PR 5"* ]]
  [ ! -s "$STATE/version-constants.stale" ]
}

@test "version-constants.stale: ten concurrent writers lose no entry (one lock for the file, #449)" {
  const_repos
  git -C "$BATS_TEST_TMPDIR/a" push -q origin HEAD:main
  git -C "$BATS_TEST_TMPDIR/b" fetch -q origin
  for n in 11 12 13 14 15 16 17 18 19 20; do
    msc --worktree "$BATS_TEST_TMPDIR/b" --pr "$n" >/dev/null 2>&1 &
  done
  wait
  [ "$(wc -l <"$STATE/version-constants.stale" | tr -d ' ')" -eq 10 ]
  [ "$(awk '{ print $1 }' "$STATE/version-constants.stale" | sort -n | paste -sd, -)" = "11,12,13,14,15,16,17,18,19,20" ]
  [ -f "$STATE/version-constants.stale.lock" ]
}

# queue_stubs: the real merge-queue.sh in direct mode with a pr-merge.sh stub that answers with
# $FX/pm-rc-<pr> (default 0) after printing $FX/pm-out, and on 0 moves main to the merged head, as
# GitHub would; PR 4 is branch a, PR 5 branch b.
queue_stubs() {
  S="$BATS_TEST_TMPDIR/s"; mkdir -p "$S"
  export ORCHESTRATE_SCRIPTS_DIR="$S" ORCHESTRATE_DIRECT_MERGE=1
  cat >"$S/pr-merge.sh" <<'PM'
#!/usr/bin/env bash
echo "$*" >>"$FX/pm-calls"
[ ! -f "$FX/pm-out" ] || cat "$FX/pm-out"
rc=$(cat "$FX/pm-rc-$4" 2>/dev/null || echo 0)
[ "$rc" != 0 ] || git -C "$BATS_TEST_TMPDIR/origin.git" update-ref refs/heads/main "$6"
exit "$rc"
PM
  chmod +x "$S/pr-merge.sh"
  cat >"$BATS_TEST_TMPDIR/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$FX/calls"
case "$*" in
  "api repos/o/r") echo '{"default_branch":"main"}' ;;
  "pr list"*"--head a "*) jq -n --arg h "$(git -C "$BATS_TEST_TMPDIR/origin.git" rev-parse refs/heads/a)" '[{number: 4, headRefOid: $h}]' ;;
  "pr list"*"--head b "*) jq -n --arg h "$(git -C "$BATS_TEST_TMPDIR/origin.git" rev-parse refs/heads/b)" '[{number: 5, headRefOid: $h}]' ;;
  "pr list"*"--base main"*) [ ! -f "$FX/rivals-fail" ] || { echo "HTTP 502" >&2; exit 1; }
    cat "$FX/open-rows" 2>/dev/null || true ;; # the open PRs' "N<TAB>FILE<TAB>BRANCH" rows (default: none)
  "api --paginate repos/o/r/pulls/"*"/files"*".patch"*) n=${3#repos/o/r/pulls/}; printf 'c.txt\tV=8\n' ;;
  "pr view"*) echo '{"state":"OPEN"}' ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
STUB
  echo body >"$BATS_TEST_TMPDIR/body.md"
  for b in a b; do
    "$SCRIPTS/merge-queue.sh" add --repo o/r --id "q$b" --worktree "$BATS_TEST_TMPDIR/$b" --branch "$b" \
      --title t --body-file "$BATS_TEST_TMPDIR/body.md" >/dev/null
  done
}

@test "merge-queue: two items bump V 7->8; after the first merges, the second is blocked before main is merged in (#449)" {
  const_repos
  queue_stubs
  # Pass 1: both pushed, neither ready (pr-merge exit 7): both waiting.
  echo 7 >"$FX/pm-rc-4"; echo 7 >"$FX/pm-rc-5"
  run "$SCRIPTS/merge-queue.sh" run-once --repo o/r
  [ "$status" -eq 0 ]
  [[ "$output" == *"qa: waiting"* && "$output" == *"qb: waiting"* ]]
  pushed=$(git -C "$BATS_TEST_TMPDIR/origin.git" rev-parse refs/heads/b)
  # Pass 2: a merges; b resumes, the base moved over c.txt, and before merging main in it is
  # judged on its own diff: main already has 8. Blocked, recorded, never merged or pushed.
  rm "$FX/pm-rc-4"; rm "$FX/pm-rc-5"
  run "$SCRIPTS/merge-queue.sh" run-once --repo o/r
  [ "$status" -eq 0 ]
  [[ "$output" == *"qa: merged"* ]]
  [[ "$output" == *"qb: blocked (stale: PR 5 sets version constant c.txt to 8 (V=8) and main already has 8;"* ]]
  [ "$(grep -c -- '--pr 5' "$FX/pm-calls")" -eq 1 ]
  [ "$(git -C "$BATS_TEST_TMPDIR/origin.git" rev-parse refs/heads/b)" = "$pushed" ]
  [ "$(cat "$STATE/version-constants.stale")" = "5 c.txt 8" ]
  run git -C "$BATS_TEST_TMPDIR/b" merge-base --is-ancestor origin/main HEAD
  [ "$status" -eq 1 ]
  # Merging main in would have been clean, the bump gone from the diff: exactly what was caught.
  t=$(git -C "$BATS_TEST_TMPDIR/b" merge-tree --write-tree HEAD origin/main)
  [ "$(git -C "$BATS_TEST_TMPDIR/b" diff --name-only origin/main "$t")" = "b.txt" ]
  # A later pass leaves it parked: only `retry` (after a new value) picks it up again.
  run "$SCRIPTS/merge-queue.sh" run-once --repo o/r
  [ "$status" -eq 0 ]
  [ "$(grep -c -- '--pr 5' "$FX/pm-calls")" -eq 1 ]
}

@test "merge-queue: an unverified constants check leaves the item waiting, unmerged and unpushed (#449)" {
  const_repos
  queue_stubs
  touch "$FX/rivals-fail"
  run "$SCRIPTS/merge-queue.sh" run-once --repo o/r
  [ "$status" -eq 0 ]
  [[ "$output" == *"qa: waiting (version constants unverified: the open PRs could not be read; will re-check)"* ]]
  [ ! -f "$FX/pm-calls" ]
  run git -C "$BATS_TEST_TMPDIR/origin.git" rev-parse -q --verify refs/heads/a
  [ "$status" -ne 0 ]
}

@test "merge-queue: a rival open PR with the same value blocks the item before anything is pushed; its own PR does not (#449)" {
  const_repos
  queue_stubs
  # PR 4 is qa's own (branch a) and already open; PR 9 is someone else's.
  printf '4\tc.txt\ta\n9\tc.txt\tother\n' >"$FX/open-rows"
  run "$SCRIPTS/merge-queue.sh" run-once --repo o/r
  [ "$status" -eq 0 ]
  [[ "$output" == *"qa: blocked (stale: the branch of $BATS_TEST_TMPDIR/a sets version constant c.txt to 8 (V=8), which earlier open PR #9 sets to 8;"* ]]
  [ ! -f "$FX/pm-calls" ]
  printf '4\tc.txt\ta\n' >"$FX/open-rows"
  run "$SCRIPTS/merge-queue.sh" retry qa --repo o/r
  run "$SCRIPTS/merge-queue.sh" run-once --repo o/r
  [[ "$output" == *"qa: waiting"* || "$output" == *"qa: merged"* ]]
  [[ "$output" != *"qa: blocked"* ]]
}

@test "merge-queue: a constants check that exits unexpectedly is an error; no version-constants file never runs it (#449)" {
  const_repos
  queue_stubs
  printf '#!/usr/bin/env bash\nif [ "$1" = constants ]; then exit 5; fi\nexit 0\n' >"$S/merge-sensitive.sh"
  chmod +x "$S/merge-sensitive.sh"
  run "$SCRIPTS/merge-queue.sh" run-once --repo o/r
  [[ "$output" == *"qa: error (merge-sensitive.sh constants exit 5"* ]]
  rm "$STATE/version-constants"
  run "$SCRIPTS/merge-queue.sh" retry qa --repo o/r
  run "$SCRIPTS/merge-queue.sh" run-once --repo o/r
  [[ "$output" != *"qa: error"* ]]
}

@test "merge-queue: exit 11 routes on pr-merge's last stale line even when a warning follows it (#449)" {
  const_repos
  queue_stubs
  rm -rf "$BATS_TEST_TMPDIR/b"
  sed -i.bak '/\tb\t/d' "$STATE/merge-queue/queue.tsv"
  echo 7 >"$FX/pm-rc-4"
  run "$SCRIPTS/merge-queue.sh" run-once --repo o/r
  echo 11 >"$FX/pm-rc-4"
  printf 'stale: PR 4 sets version constant c.txt to 8 (V=8), which earlier open PR #3 sets to 8\nwarning: could not take sensitive.flock; left to expire\n' >"$FX/pm-out"
  run "$SCRIPTS/merge-queue.sh" run-once --repo o/r
  [[ "$output" == *"qa: blocked (PR 4: PR 4 sets version constant c.txt to 8"* ]]
}

@test "merge-queue: exit 11 routes on pr-merge's last line only; an older constant line is ignored (#449)" {
  const_repos
  queue_stubs
  rm -rf "$BATS_TEST_TMPDIR/b"
  sed -i.bak '/\tb\t/d' "$STATE/merge-queue/queue.tsv"
  echo 7 >"$FX/pm-rc-4"
  run "$SCRIPTS/merge-queue.sh" run-once --repo o/r
  [[ "$output" == *"qa: waiting"* ]]
  # An earlier pass's constant line stays in the log; this attempt's refusal is a plain stale.
  echo "stale: PR 4 sets version constant c.txt to 8 (V=8), which earlier open PR #3 sets to 8" >>"$STATE/merge-queue/logs/qa.log"
  echo 11 >"$FX/pm-rc-4"
  echo "stale: PR 4 touches merge-sensitive c.txt and is 1 commit(s) behind main, which touch c.txt" >"$FX/pm-out"
  run "$SCRIPTS/merge-queue.sh" run-once --repo o/r
  [ "$status" -eq 0 ]
  [[ "$output" == *"qa: waiting (base moved past a merge-sensitive path"* ]]
  [ -f "$STATE/merge-queue/qa.refresh" ]
}

@test "merge-queue: exit 9 with an unverified gate and nothing attempted is held under its reason; any other exit 9 is an unknown outcome (#575)" {
  const_repos
  queue_stubs
  rm -rf "$BATS_TEST_TMPDIR/b"
  sed -i.bak '/\tb\t/d' "$STATE/merge-queue/queue.tsv"
  echo 9 >"$FX/pm-rc-4"
  echo "unverified: PR 4 has 250+ commits (GitHub lists no more) and no --head was given, so a version bump hidden by a merge of the base cannot be ruled out; nothing was attempted" >"$FX/pm-out"
  run "$SCRIPTS/merge-queue.sh" run-once --repo o/r
  [ "$status" -eq 0 ]
  [[ "$output" == *"qa: held (PR 4 not merged, unverified: PR 4 has 250+ commits (GitHub lists no more) and no --head was given, so a version bump hidden by a merge of the base cannot be ruled out; pr-merge.sh attempted nothing, every pass re-checks it)"* ]]
  run "$SCRIPTS/merge-queue.sh" status --repo o/r
  [[ "$output" == *"qa"*"held"* ]]
  # Held, not parked: the next pass tries again. Its own exit 9 with no such line (the merge's
  # readback failed) is an unknown outcome, though an earlier pass's line is still in the log.
  echo "unverified: the merge of PR 4 may or may not have happened (exit 1, readback failed); run again to reconcile" >"$FX/pm-out"
  run "$SCRIPTS/merge-queue.sh" run-once --repo o/r
  [ "$status" -eq 0 ]
  [[ "$output" == *"qa: waiting (merge outcome unknown; will reconcile)"* ]]
  [ "$(grep -c -- '--pr 4' "$FX/pm-calls")" -eq 2 ]
}

@test "merge-queue: pr-merge's line for a paths failure that printed nothing holds the item under it, not an unknown outcome (#582)" {
  const_repos
  queue_stubs
  rm -rf "$BATS_TEST_TMPDIR/b"
  sed -i.bak '/\tb\t/d' "$STATE/merge-queue/queue.tsv"
  echo 9 >"$FX/pm-rc-4"
  echo "unverified: merge-sensitive.sh paths exited 2 with no output; nothing was attempted" >"$FX/pm-out"
  run "$SCRIPTS/merge-queue.sh" run-once --repo o/r
  [ "$status" -eq 0 ]
  [[ "$output" == *"qa: held (PR 4 not merged, unverified: merge-sensitive.sh paths exited 2 with no output; pr-merge.sh attempted nothing, every pass re-checks it)"* ]]
  [[ "$output" != *"merge outcome unknown"* ]]
}

@test "headers: -h prints exactly the header comment" {
  for s in merge-sensitive.sh pr-merge.sh merge-queue.sh; do
    [ "$("$SCRIPTS/$s" -h)" = "$(awk 'NR == 1 { next } /^#/ { print; next } { exit }' "$SCRIPTS/$s")" ]
  done
}
