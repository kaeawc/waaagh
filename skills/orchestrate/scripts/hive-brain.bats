#!/usr/bin/env bats
# Self-test for hive-brain.sh: the learnings of every campaign rendered as one Hive Brain document,
# the credential refusal, and the sync ledger that says when the Brain is stale.
# Run: bats hive-brain.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  ROOT="$(cd "$SCRIPTS/../../.." && pwd)"
  export ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state" ORCHESTRATE_NOW=1794096000 # 2026-11-08
}

H() { "$SCRIPTS/hive-brain.sh" "$@"; }
# learn REPO_SLUG ID TITLE SCOPE [RULE]: one learning file as learning.sh writes it.
learn() {
  local d="$ORCHESTRATE_STATE_DIR/$1/learnings"
  mkdir -p "$d"
  cat >"$d/$2.md" <<EOF
---
id: $2
title: $3
date: 2026-11-08
trigger: procedural
scope: $4
roles: all
source: test
upstream:
---
**Rule:** ${5:-Rule for $3.}

**Why:** Because.

**How to apply:** Do it.

## History
- 2026-11-08 created (procedural): test
EOF
  echo "# index" >"$d/INDEX.md"
}

@test "render puts global learnings first, then each repository's own, without History or INDEX" {
  learn o__a 2026-11-08-local-a "Local rule A" repo
  learn o__b 2026-11-08-global-b "Global rule B" global
  run H render
  [ "$status" -eq 0 ]
  [[ "$output" == "# waaagh operations"* ]]
  [[ "$output" == *"## Every repository"*"### Global rule B"*"_From o/b._"*"## o/a"*"### Local rule A"* ]]
  [[ "$output" != *"## History"* ]]
  [[ "$output" != *"# index"* ]]
  [[ "$output" != *"## o/b"* ]]
}

@test "render --scope global leaves repository learnings out, --repo limits the repositories" {
  learn o__a 2026-11-08-local-a "Local rule A" repo
  learn o__b 2026-11-08-global-b "Global rule B" global
  run H render --scope global
  [ "$status" -eq 0 ]
  [[ "$output" == *"Global rule B"* && "$output" != *"Local rule A"* ]]
  run H render --repo o/a
  [ "$status" -eq 0 ]
  [[ "$output" == *"Local rule A"* && "$output" != *"Global rule B"* ]]
}

@test "a name linked to a campaign dir (#667) is rendered and counted once, and --repo by it still works" {
  learn kaeawc__simee 2026-11-08-global-t "T1" global
  learn kaeawc__simee 2026-11-08-local-t "L1" repo
  ln -s kaeawc__simee "$ORCHESTRATE_STATE_DIR/auto-mobile-oss__simee"
  run H render
  [ "$status" -eq 0 ]
  [ "$(grep -c '^### T1$' <<<"$output")" = 1 ]
  [ "$(grep -c '^### L1$' <<<"$output")" = 1 ]
  [[ "$output" == *"_From kaeawc/simee._"* && "$output" != *auto-mobile-oss* ]]
  run H status
  [[ "$output" == *"learnings=2"* ]]
  run H render --repo auto-mobile-oss/simee
  [ "$(grep -c '^### L1$' <<<"$output")" = 1 ]
}

@test "render refuses a learning that looks like a credential" {
  learn o__a 2026-11-08-leak "Leaky" repo "Use ghp_abcdefghijklmnopqrstuvwxyz0123456789 to push."
  run H render
  [ "$status" -eq 3 ]
  [[ "$output" == *"look like a credential"* ]]
}

@test "render with no learnings says so; --out writes the file" {
  run H render --out "$BATS_TEST_TMPDIR/brain.md"
  [ "$status" -eq 0 ]
  [ "$output" = "$BATS_TEST_TMPDIR/brain.md" ]
  grep -q '_No learnings recorded yet._' "$BATS_TEST_TMPDIR/brain.md"
}

@test "status is never before a record, no after it, and yes once a learning changes" {
  learn o__a 2026-11-08-local-a "Local rule A" repo
  run H status
  [ "$status" -eq 0 ]
  [[ "$output" == *"stale=never"* && "$output" == *"learnings=1"* ]]
  sha=$(H status | sed -n 's/^current_sha=//p')
  run H record --sha "$sha" --brain "waaagh operations" --brain-id br_1
  [ "$status" -eq 0 ]
  run H status
  [[ "$output" == *"stale=no"* && "$output" == *"brain=waaagh operations"* && "$output" == *"brain_id=br_1"* ]]
  [[ "$output" == *"last_sync_at=2026-11-08T00:00:00Z"* ]]
  learn o__a 2026-11-08-local-c "Local rule C" repo
  run H status
  [[ "$output" == *"stale=yes"* && "$output" == *"learnings=2"* ]]
  # A later record keeps the brain it does not name.
  sha=$(H status | sed -n 's/^current_sha=//p')
  H record --sha "$sha"
  [ "$(jq -r .brain_id "$ORCHESTRATE_STATE_DIR/hive-brain.json")" = br_1 ]
}

@test "status --scope global counts only the global learnings" {
  learn o__a 2026-11-08-local-a "Local rule A" repo
  learn o__b 2026-11-08-global-b "Global rule B" global
  run H status --scope global
  [ "$status" -eq 0 ]
  [[ "$output" == *"learnings=1"* ]]
}

@test "usage: record needs a sha, a bad scope or flag is refused" {
  run H record --sha nope
  [ "$status" -eq 2 ]
  run H render --scope team
  [ "$status" -eq 2 ]
  run H render --bogus
  [ "$status" -eq 2 ]
  run H
  [ "$status" -eq 2 ]
}

@test "the hive skills and the README name the script, and -h prints the header" {
  grep -qF 'hive-brain.sh' "$ROOT/skills/hive-learnings/SKILL.md"
  grep -qF 'hive-brain.sh' "$ROOT/skills/hive-cloud-agent/SKILL.md"
  grep -qF '`hive-brain.sh`' "$ROOT/README.md"
  run H -h
  [ "$status" -eq 0 ]
  [[ "$output" == *"Usage: hive-brain.sh"* ]]
}
