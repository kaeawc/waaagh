#!/usr/bin/env bats
# Self-test for hive-launch.sh (#459): the Snapshot's recorded toolchain hash and its staleness
# warning, the one-issue-per-worker check on a brief, and the context pack rendered from an issue's
# file list. Run: bats hive-launch.bats

bats_require_minimum_version 1.5.0

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  export ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state" ORCHESTRATE_NOW=1797134400 # 2026-12-13
  REPO="$BATS_TEST_TMPDIR/repo"
  git init -q "$REPO"
  printf 'fn main() {}\n' >"$REPO/main.rs"
  printf '[[package]]\nname = "a"\n' >"$REPO/Cargo.lock"
  printf '[toolchain]\nchannel = "1.83"\n' >"$REPO/rust-toolchain.toml"
  mkdir -p "$REPO/.hive"
  printf 'setup: cargo fetch\n' >"$REPO/.hive/environment.yml"
  git -C "$REPO" add -A
  git -C "$REPO" commit -qm init
}

L() { "$SCRIPTS/hive-launch.sh" "$@"; }
commit() { git -C "$REPO" commit -qam "${1:-change}"; }

@test "snapshot-hash covers tracked lockfiles, pins and setup files only" {
  run L snapshot-hash --checkout "$REPO"
  [ "$status" -eq 0 ]
  [[ "$output" == *"files=3"* ]]
  [[ "$output" =~ hash=[0-9a-f]{64} ]]
  first=$output
  # A source change, or an untracked lockfile, leaves it alone.
  printf 'fn main() { println!("x"); }\n' >"$REPO/main.rs"
  commit
  printf 'lock\n' >"$REPO/yarn.lock"
  run L snapshot-hash --checkout "$REPO"
  [ "$output" = "$first" ]
  # A dependency change moves it.
  printf '[[package]]\nname = "b"\n' >"$REPO/Cargo.lock"
  run L snapshot-hash --checkout "$REPO"
  [ "$output" != "$first" ]
}

@test "snapshot-check says never, then no after a record, then warns yes when the pins change" {
  run L snapshot-check --repo o/r --checkout "$REPO"
  [ "$status" -eq 0 ]
  [[ "$output" == *"snapshot_id=-"*"stale=never"* ]]

  run L snapshot-record --repo o/r --id r-2026-12-13 --checkout "$REPO"
  [ "$status" -eq 0 ]
  [[ "$output" == "recorded o/r snapshot r-2026-12-13 hash "* ]]
  [ "$(cut -f1,2,4 "$ORCHESTRATE_STATE_DIR/hive/snapshots.tsv")" = $'o/r\tr-2026-12-13\t2026-12-13T04:00:00Z' ]

  run L snapshot-check --repo o/r --checkout "$REPO"
  [ "$status" -eq 0 ]
  [[ "$output" == *"snapshot_id=r-2026-12-13"*"recorded_at=2026-12-13T04:00:00Z"*"stale=no"* ]]

  printf '[toolchain]\nchannel = "1.84"\n' >"$REPO/rust-toolchain.toml"
  commit
  run --separate-stderr L snapshot-check --repo o/r --checkout "$REPO"
  [ "$status" -eq 0 ]
  [[ "$output" == *"stale=yes"* ]]
  [[ "$stderr" == *"warning: o/r's Snapshot r-2026-12-13"*"Rebuild it"* ]]
}

@test "snapshot-record keeps one row per repository, replacing the old one" {
  L snapshot-record --repo o/r --id old --checkout "$REPO"
  L snapshot-record --repo o/other --id keep --checkout "$REPO"
  L snapshot-record --repo o/r --id new --checkout "$REPO"
  run cut -f1,2 "$ORCHESTRATE_STATE_DIR/hive/snapshots.tsv"
  [ "$output" = $'o/other\tkeep\no/r\tnew' ]
}

@test "snapshot commands refuse a bad repository, id or checkout with exit 2" {
  run L snapshot-check --checkout "$REPO"
  [ "$status" -eq 2 ]
  run L snapshot-record --repo o/r --checkout "$REPO"
  [ "$status" -eq 2 ]
  run L snapshot-record --repo o/r --id 'a b' --checkout "$REPO"
  [ "$status" -eq 2 ]
  run L snapshot-hash --checkout "$BATS_TEST_TMPDIR/none"
  [ "$status" -eq 2 ]
  [[ "$output" == *"no such checkout"* ]]
  mkdir "$BATS_TEST_TMPDIR/plain"
  run L snapshot-hash --checkout "$BATS_TEST_TMPDIR/plain"
  [ "$status" -eq 2 ]
  [[ "$output" == *"not a git checkout"* ]]
  [ ! -e "$ORCHESTRATE_STATE_DIR/hive/snapshots.tsv" ]
}

@test "one-issue prints the one issue a brief names, counting repeats and links once" {
  printf 'Implement #459 (https://github.com/o/r/issues/459, o/r#459). Colour #fff, see a.md#12.\n' >"$BATS_TEST_TMPDIR/brief"
  run L one-issue --brief "$BATS_TEST_TMPDIR/brief"
  [ "$status" -eq 0 ]
  [ "$output" = "issue=459" ]
  run L one-issue <<<"An investigation with no issue."
  [ "$status" -eq 0 ]
  [ "$output" = "issue=" ]
}

@test "one-issue refuses a brief naming several issues with exit 3, unless --allow-multi" {
  printf 'Do #12, then o/r#13 and https://github.com/o/r/issues/14.\n' >"$BATS_TEST_TMPDIR/brief"
  run --separate-stderr L one-issue --brief "$BATS_TEST_TMPDIR/brief"
  [ "$status" -eq 3 ]
  [ -z "$output" ]
  [[ "$stderr" == *"names 3 issues (12,13,14)"*"One issue per worker"* ]]
  run L one-issue --allow-multi <"$BATS_TEST_TMPDIR/brief"
  [ "$status" -eq 0 ]
  [ "$output" = "issues=12,13,14" ]
  run L one-issue --brief "$BATS_TEST_TMPDIR/missing"
  [ "$status" -eq 2 ]
}

@test "context-pack renders the read and stay-off lists from an issue's file list" {
  printf '# files for #459\n- `main.rs`\n./Cargo.lock  # the lock\n\nsrc/new.rs\nmain.rs\n' >"$BATS_TEST_TMPDIR/read"
  printf 'docs/map.md\nCargo.lock\n' >"$BATS_TEST_TMPDIR/avoid"
  run --separate-stderr L context-pack --read "$BATS_TEST_TMPDIR/read" --avoid "$BATS_TEST_TMPDIR/avoid" --checkout "$REPO"
  [ "$status" -eq 0 ]
  expected='## Context pack

Read these first, and only these until a step needs more:

- `main.rs`
- `Cargo.lock`
- `src/new.rs` (new)

Stay off these: other lanes write them, or they do not bear on this issue:

- `docs/map.md`

Search for anything else you need (grep, the symbol, the test name); do not read a project map end to end.'
  [ "$output" = "$expected" ]
  [[ "$stderr" == *"Cargo.lock is in both lists; kept in the read list"* ]]
}

@test "context-pack takes paths from an issue body, caps the list at --max and warns under 3" {
  cat >"$BATS_TEST_TMPDIR/body" <<'EOF'
Touches `skills/hive-cloud-agent/SKILL.md`, `dev/test.sh` and `Cargo.lock`, not `<state dir>/x.md`,
`hive_list_snapshots`, `--max`, `https://hive.codes/mcp` or `1.5`. Also `a/b.sh`.
EOF
  run --separate-stderr L context-pack --issue-body "$BATS_TEST_TMPDIR/body" --max 3
  [ "$status" -eq 0 ]
  [[ "$output" == *'- `skills/hive-cloud-agent/SKILL.md`'*'- `dev/test.sh`'*'- `Cargo.lock`'* ]]
  [[ "$output" != *"a/b.sh"* && "$output" != *"hive_list_snapshots"* && "$output" != *"x.md"* ]]
  [[ "$output" != *"Stay off"* && "$output" != *"(new)"* ]]
  [[ "$stderr" == *"1 more files left out of the read list (--max 3): a/b.sh"* ]]
  run --separate-stderr L context-pack --read - <<<"one.md"
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"only 1 files to read first"* ]]
}

@test "context-pack refuses an empty read list with exit 3, and bad input with exit 2" {
  run L context-pack --read - <<<"# nothing"
  [ "$status" -eq 3 ]
  [[ "$output" == *"no files to read first"* ]]
  run L context-pack --read "$BATS_TEST_TMPDIR/missing"
  [ "$status" -eq 2 ]
  run L context-pack --read - --max 0 <<<"a.md"
  [ "$status" -eq 2 ]
  run L context-pack --read - --checkout "$BATS_TEST_TMPDIR/none" <<<"a.md"
  [ "$status" -eq 2 ]
}

@test "usage: no command or an unknown one exits 2, -h prints the header" {
  run L
  [ "$status" -eq 2 ]
  run L launch
  [ "$status" -eq 2 ]
  run L one-issue --bogus
  [ "$status" -eq 2 ]
  run L -h
  [ "$status" -eq 0 ]
  [[ "$output" == *"Usage: hive-launch.sh <command>"* ]]
}

@test "a value flag given last with no value exits 2 and names the flag" {
  run L one-issue --brief
  [ "$status" -eq 2 ]
  [[ "$output" == *"--brief needs a value"* ]]
  run L context-pack --read
  [ "$status" -eq 2 ]
}

@test "context-pack de-duplicates a path containing a space" {
  run L context-pack --read - <<<$'a b.md\nc.md\na b.md\nd.md'
  [ "$status" -eq 0 ]
  [ "$(grep -c '`a b.md`' <<<"$output")" -eq 1 ]
}
