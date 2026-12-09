#!/usr/bin/env bats
# registry-merge.sh with real git (#458): a local bare origin, a lane clone and a main clone; the
# registry files are listed in the state dir's merge-sensitive, the checks in registry-checks.
# Run: bats registry-merge.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  O="$BATS_TEST_TMPDIR/origin.git" M="$BATS_TEST_TMPDIR/main" W="$BATS_TEST_TMPDIR/lane"
  SD="$ORCHESTRATE_STATE_DIR/o__r"
  mkdir -p "$SD"
  printf '# registries\ndocs/*.md\nCargo.toml\nschema/\nbudget/\n' >"$SD/merge-sensitive"
  git init -q --bare -b main "$O"
  git clone -q "$O" "$M" 2>/dev/null
  repo_config "$M"
  mkdir -p "$M/docs" "$M/src" "$M/schema" "$M/budget"
  printf '# Methods\n\n| Method | Notes |\n|---|---|\n| alpha | first |\n| delta | fourth |\n| zulu | last |\n\nEnd.\n' >"$M/docs/methods.md"
  printf '[package]\nname = "x"\n\n[dependencies]\nalpha = "1"\nb1 = "1"\nb2 = "1"\nb3 = "1"\nzeta = "1"\n\n[[bin]]\nname = "a"\n' >"$M/Cargo.toml"
  printf '{\n  "tools": {\n    "a": 1,\n    "b": 2,\n    "c": 3,\n    "d": 4\n  },\n  "other": {\n    "a": 1\n  }\n}\n' >"$M/schema/map.json"
  printf 'max_bytes = 1000\n' >"$M/budget/tools-list.txt"
  echo a1 >"$M/src/a.txt"
  commit "$M" init; git -C "$M" push -q origin HEAD:main
  git -C "$O" symbolic-ref HEAD refs/heads/main
  git clone -q "$O" "$W" 2>/dev/null
  repo_config "$W"
  git -C "$W" switch -q -c lane
}

# repo_config REPO: per-repo settings, so CI's global git config (signing on, gpg.program false)
# cannot reach the fixtures' commits or the script's merge commit.
repo_config() { git -C "$1" config commit.gpgsign false; git -C "$1" config tag.gpgsign false; }
# three FILE BASE OURS THEIRS (printf %b strings): FILE on main as BASE, the lane reset to main,
# then the lane makes it OURS and main makes it THEIRS.
three() {
  mkdir -p "$M/$(dirname "$1")"; printf '%b' "$2" >"$M/$1"; push_main base
  git -C "$W" fetch -q origin; git -C "$W" reset -q --hard origin/main
  printf '%b' "$3" >"$W/$1"; commit "$W" lane
  printf '%b' "$4" >"$M/$1"; push_main main
}
# aborted HEAD: no merge in progress, the lane still at HEAD, the worktree clean.
aborted() {
  [ "$(git -C "$W" rev-parse HEAD)" = "$1" ]
  [ -z "$(git -C "$W" rev-parse -q --verify MERGE_HEAD || true)" ]
  [ -z "$(git -C "$W" status --porcelain --untracked-files=normal)" ]
}

commit() { git -C "$1" add -A; git -C "$1" commit -qm "$2"; }
push_main() { commit "$M" "$1"; git -C "$M" push -q origin HEAD:main; }
# put REPO FILE AFTER-LINE NEW-LINE: insert NEW-LINE after the first line equal to AFTER-LINE.
put() { awk -v a="$3" -v n="$4" '{ print } !done && $0 == a { print n; done = 1 }' "$1/$2" >"$1/$2.tmp"; mv "$1/$2.tmp" "$1/$2"; }
rmg() { "$SCRIPTS/registry-merge.sh" --worktree "$W" --base main --repo o/r "$@"; }

@test "two-sided row additions in a Markdown table merge with both rows in key order" {
  printf 'printf x >>%q\n' "$BATS_TEST_TMPDIR/ran" >"$SD/registry-checks"
  put "$W" docs/methods.md '| alpha | first |' '| charlie | third |'; commit "$W" lane
  put "$M" docs/methods.md '| alpha | first |' '| bravo | second |'; push_main main
  run rmg
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "resolved: docs/methods.md" ]
  [[ "$output" == *"check ok: printf x >>"* ]]
  [ "${lines[${#lines[@]}-1]}" = "merged, resolved: docs/methods.md" ]
  [ "$(grep '^| [a-z]' "$W/docs/methods.md" | cut -d' ' -f2 | tr '\n' ' ')" = "alpha bravo charlie delta zulu " ]
  [ "$(cat "$BATS_TEST_TMPDIR/ran")" = x ]
  [ -z "$(git -C "$W" status --porcelain)" ]
  git -C "$W" rev-parse -q --verify HEAD^2
}

@test "two-sided additions in a TOML table keep both in key order; two new tables at one spot are refused" {
  put "$W" Cargo.toml 'alpha = "1"' 'alpha3 = "1"'; printf '\n[[bin]]\nname = "lane"\n' >>"$W/Cargo.toml"; commit "$W" lane
  put "$M" Cargo.toml 'alpha = "1"' 'alpha2 = "1"'; push_main main
  run rmg --no-commit
  [ "$status" -eq 0 ]
  [ "$output" = $'resolved: Cargo.toml\nmerged, resolved: Cargo.toml' ]
  [ "$(sed -n '5,7p' "$W/Cargo.toml" | tr '\n' ' ')" = 'alpha = "1" alpha2 = "1" alpha3 = "1" ' ]
  [ "$(tail -n 4 "$W/Cargo.toml" | tr '\n' '|')" = 'name = "a"||[[bin]]|name = "lane"|' ]
  # --no-commit: the merge stays staged.
  git -C "$W" rev-parse -q --verify MERGE_HEAD
  [ -z "$(git -C "$W" diff --name-only)" ]
  git -C "$W" merge --abort
  # Both sides append a table at the end: each block opens a scope, so it is refused.
  printf '\n[[bin]]\nname = "main"\n' >>"$M/Cargo.toml"; push_main main2
  head=$(git -C "$W" rev-parse HEAD)
  run rmg
  [ "$status" -eq 3 ]
  [ "$output" = $'conflict: Cargo.toml (both sides insert at the same place across a table boundary)\nstopped: 1 conflicted file(s) it cannot resolve; merge aborted' ]
  aborted "$head"
}

@test "unsorted rows at one spot go ours then theirs; rows both sides added go in once" {
  printf 'schema/\n' >"$SD/merge-sensitive"
  printf 'zz\naa\nqq\nbb\n' >"$M/schema/list.txt"; push_main list
  git -C "$W" pull -q --no-rebase origin main 2>/dev/null
  put "$W" schema/list.txt zz same; printf 'lane2\nlane1\n' >>"$W/schema/list.txt"; commit "$W" lane
  put "$M" schema/list.txt zz same; printf 'main\n' >>"$M/schema/list.txt"; push_main main
  run rmg
  [ "$status" -eq 0 ]
  [ "$(tr '\n' ' ' <"$W/schema/list.txt")" = "zz same aa qq bb lane2 lane1 main " ]
}

@test "a conflicting edit of one row stops it and aborts the merge" {
  sed -i.bak 's/| alpha | first |/| alpha | the first |/' "$W/docs/methods.md"; rm "$W/docs/methods.md.bak"; commit "$W" lane
  put "$M" docs/methods.md '| alpha | first |' '| bravo | second |'; push_main main
  head=$(git -C "$W" rev-parse HEAD)
  run rmg
  [ "$status" -eq 3 ]
  [ "${lines[0]}" = "conflict: docs/methods.md (a base row changed or removed on our side)" ]
  [ "${lines[1]}" = "stopped: 1 conflicted file(s) it cannot resolve; merge aborted" ]
  aborted "$head"
  [ "$(grep -c '^<<<<<<<' "$W/docs/methods.md" || true)" = 0 ]
}

@test "a non-registry conflicted file stops it even when a registry file resolves" {
  echo lane >"$W/src/a.txt"; put "$W" docs/methods.md '| delta | fourth |' '| echo | fifth |'; commit "$W" lane
  echo main >"$M/src/a.txt"; put "$M" docs/methods.md '| delta | fourth |' '| foxtrot | sixth |'; push_main main
  head=$(git -C "$W" rev-parse HEAD)
  run rmg
  [ "$status" -eq 3 ]
  [[ "$output" == *"resolved: docs/methods.md"* ]]
  [[ "$output" == *"conflict: src/a.txt (not a registry file)"* ]]
  aborted "$head"
  [ "$(cat "$W/src/a.txt")" = lane ]
}

@test "a TOML key the clean merge duplicates stops it and aborts the merge" {
  put "$W" Cargo.toml '[dependencies]' 'serde = "1"'; commit "$W" lane
  put "$M" Cargo.toml 'zeta = "1"' 'serde = "1.0"'; push_main main
  head=$(git -C "$W" rev-parse HEAD)
  run rmg
  [ "$status" -eq 4 ]
  [ "$output" = $'dup: Cargo.toml: dependencies.serde (lines 5, 11)\nstopped: duplicate keys; merge aborted' ]
  aborted "$head"
}

@test "a TOML header the merge duplicates stops it; one a side already repeats only warns" {
  printf '\n[dependencies]\nother = "1"\n\n[[bin]]\nname = "b"\n' >>"$W/Cargo.toml"; commit "$W" lane
  echo main >"$M/src/a.txt"; push_main main
  run rmg
  [ "$status" -eq 0 ]
  [ "$output" = $'warn: dup (pre-existing): Cargo.toml: [dependencies] (lines 4, 14)\nmerged clean' ]
  git -C "$W" reset -q --hard HEAD~2
  put "$W" Cargo.toml 'name = "x"' '[x]'; commit "$W" lane2
  printf '\n[x]\n' >>"$M/Cargo.toml"; push_main main2
  head=$(git -C "$W" rev-parse HEAD)
  run rmg
  [ "$status" -eq 4 ]
  [ "${lines[0]}" = "dup: Cargo.toml: [x] (lines 3, 15)" ]
  aborted "$head"
}

@test "a duplicate Markdown first column is reported" {
  put "$W" docs/methods.md '| alpha | first |' '| kilo | lane |'; commit "$W" lane
  put "$M" docs/methods.md '| zulu | last |' '| kilo | main |'; push_main main
  run rmg
  [ "$status" -eq 4 ]
  [ "$output" = $'dup: docs/methods.md: kilo (lines 6, 9)\nstopped: duplicate keys; merge aborted' ]
}

@test "a duplicate JSON key in one object is reported, the same key in another object is not" {
  put "$W" schema/map.json '    "a": 1,' '    "x": 9,'; commit "$W" lane
  put "$M" schema/map.json '    "c": 3,' '    "x": 8,'; push_main main
  run rmg
  [ "$status" -eq 4 ]
  [ "$output" = $'dup: schema/map.json: x (lines 4, 7)\nstopped: duplicate keys; merge aborted' ]
}

@test "the declared check runs and its failure stops the merge" {
  printf '# checks\ntrue\ntest -f ok-marker\n' >"$SD/registry-checks"
  echo lane >"$W/src/b.txt"; commit "$W" lane
  echo main >"$M/src/a.txt"; push_main main
  head=$(git -C "$W" rev-parse HEAD)
  run rmg
  [ "$status" -eq 5 ]
  [ "${lines[0]}" = "check ok: true" ]
  [ "${lines[1]}" = "check failed (exit 1): test -f ok-marker" ]
  [ "${lines[${#lines[@]}-1]}" = "stopped: a declared check failed; merge aborted" ]
  aborted "$head"
}

@test "a check that changes files fails, and what it wrote is cleaned up" {
  printf 'echo junk >>src/a.txt; echo new >src/new.txt\n' >"$SD/registry-checks"
  echo lane >"$W/src/b.txt"; commit "$W" lane
  echo main >"$M/src/c.txt"; push_main main
  head=$(git -C "$W" rev-parse HEAD)
  run rmg
  [ "$status" -eq 5 ]
  [ "${lines[0]}" = "check changed files: echo junk >>src/a.txt; echo new >src/new.txt" ]
  aborted "$head"
  [ "$(cat "$W/src/a.txt")" = a1 ]
}

@test "a raised budget baseline fails; a lowered one passes" {
  printf 'budget: budget/tools-list.txt\n' >"$SD/registry-checks"
  printf 'max_bytes = 1100\n' >"$W/budget/tools-list.txt"; commit "$W" lane
  echo main >"$M/src/a.txt"; push_main main
  run rmg
  [ "$status" -eq 6 ]
  [ "$output" = $'budget: budget/tools-list.txt: raised 1000 -> 1100 (number 1)\nstopped: a budget baseline was raised; merge aborted' ]
  printf 'max_bytes = 900\n' >"$W/budget/tools-list.txt"; commit "$W" lower
  run rmg
  [ "$status" -eq 0 ]
  [ "$output" = "merged clean" ]
}

@test "up to date, a fast-forward, and usage" {
  run rmg
  [ "$status" -eq 0 ]
  [ "$output" = "up-to-date" ]
  echo main >"$M/src/a.txt"; push_main main
  run rmg
  [ "$output" = "merged clean (fast-forward)" ]
  run "$SCRIPTS/registry-merge.sh"
  [ "$status" -eq 2 ]
  echo dirty >"$W/src/a.txt"
  run rmg
  [ "$status" -eq 2 ]
  [[ "$output" == *"is not clean"* ]]
}

@test "an edit on the base branch or a deleted registry file stays conflicted with its reason" {
  put "$W" docs/methods.md '| alpha | first |' '| bravo | second |'; echo '[x]' >>"$W/Cargo.toml"; commit "$W" lane
  sed -i.bak 's/| alpha | first |/| alpha | 1st |/' "$M/docs/methods.md"; rm "$M/docs/methods.md.bak"
  git -C "$M" rm -q Cargo.toml; push_main main
  run rmg
  [ "$status" -eq 3 ]
  [[ "$output" == *"conflict: docs/methods.md (a base row changed or removed on the base branch)"* ]]
  [[ "$output" == *"conflict: Cargo.toml (deleted on the base branch)"* ]]
}

@test "a budget baseline whose count of numbers changed is refused" {
  printf 'budget: budget/tools-list.txt\n' >"$SD/registry-checks"
  printf 'max_bytes = 1000\nmax_tools = 40\n' >"$W/budget/tools-list.txt"; commit "$W" lane
  echo main >"$M/src/a.txt"; push_main main
  run rmg
  [ "$status" -eq 6 ]
  [ "${lines[0]}" = "budget: budget/tools-list.txt: the count of numbers changed, cannot compare" ]
}

# The cases below come from the #458 review probes: each ends merged correctly or refused.

# refused HEAD FILE: the same-spot refusal for FILE, the merge aborted, the lane still at HEAD.
refused() {
  [ "$status" -eq 3 ]
  [ "$output" = "conflict: $2 (both sides insert at the same place across a table boundary)"$'\nstopped: 1 conflicted file(s) it cannot resolve; merge aborted' ]
  aborted "$1"
}

@test "a block that opens a table or section where the other side adds rows is refused" {
  # A dev-dependency next to a runtime one (q5): placed after it, zstd would become a dev-dependency.
  three Cargo.toml '[package]\nname = "x"\n\n[dependencies]\nanyhow = "1"\n' \
    '[package]\nname = "x"\n\n[dependencies]\nanyhow = "1"\n\n[dev-dependencies]\nproptest = "1"\n' \
    '[package]\nname = "x"\n\n[dependencies]\nanyhow = "1"\nzstd = "0.13"\n'
  head=$(git -C "$W" rev-parse HEAD)
  run rmg
  refused "$head" Cargo.toml
  # The same with no blank lines and the sides swapped (q1): key order would put the header first.
  three Cargo.toml '[package]\nname = "x"\n\n[dependencies]\nanyhow = "1"\n' \
    '[package]\nname = "x"\n\n[dependencies]\nanyhow = "1"\nzstd = "0.13"\n' \
    '[package]\nname = "x"\n\n[dependencies]\nanyhow = "1"\n[dev-dependencies]\nproptest = "1"\n'
  head=$(git -C "$W" rev-parse HEAD)
  run rmg
  refused "$head" Cargo.toml
  # Two new tables at one spot.
  three Cargo.toml '[a]\nb = 1\n' '[a]\nb = 1\n[c]\nx = 1\n' '[a]\nb = 1\n[d]\ny = 2\n'
  head=$(git -C "$W" rev-parse HEAD)
  run rmg
  refused "$head" Cargo.toml
  # A Markdown section with its table after a table that main extends (q7).
  three docs/api.md '## A\n\n| K | v |\n|---|---|\n| a | 1 |\n' \
    '## A\n\n| K | v |\n|---|---|\n| a | 1 |\n\n## B\n\n| K | v |\n|---|---|\n| b | 1 |\n' \
    '## A\n\n| K | v |\n|---|---|\n| a | 1 |\n| c | 1 |\n'
  head=$(git -C "$W" rev-parse HEAD)
  run rmg
  refused "$head" docs/api.md
  # Text after a table row ends the table; a JSON object opened at the spot is a new scope.
  three docs/t.md '| K | v |\n|---|---|\n| a | 1 |\n' '| K | v |\n|---|---|\n| a | 1 |\nnote\n' '| K | v |\n|---|---|\n| a | 1 |\n| c | 1 |\n'
  head=$(git -C "$W" rev-parse HEAD)
  run rmg
  refused "$head" docs/t.md
  three schema/m.json '{\n  "a": 1,\n  "z": 2\n}\n' '{\n  "a": 1,\n  "b": {\n  "c": 3,\n  "z": 2\n}\n' '{\n  "a": 1,\n  "y": 5,\n  "z": 2\n}\n'
  head=$(git -C "$W" rev-parse HEAD)
  run rmg
  refused "$head" schema/m.json
}

@test "equal lines in different blocks both stay; the duplicate check decides (q2)" {
  # Both at one spot: the lane's block opens a table, so it is refused, never folded into one line.
  three Cargo.toml '[dependencies.bar]\nversion = "1"\n' '[dependencies.bar]\nversion = "1"\n[dependencies.foo]\nfeatures = ["x"]\n' \
    '[dependencies.bar]\nversion = "1"\nfeatures = ["x"]\n'
  head=$(git -C "$W" rev-parse HEAD)
  run rmg
  refused "$head" Cargo.toml
  # At different spots: both features lines stay, one in each table, and that is no duplicate.
  three Cargo.toml '[dependencies.bar]\nversion = "1"\nz = 1\n' '[dependencies.bar]\nversion = "1"\nz = 1\n[dependencies.foo]\nfeatures = ["x"]\n' \
    '[dependencies.bar]\nversion = "1"\nfeatures = ["x"]\nz = 1\n'
  run rmg
  [ "$status" -eq 0 ]
  [ "$(tr '\n' '|' <"$W/Cargo.toml")" = '[dependencies.bar]|version = "1"|features = ["x"]|z = 1|[dependencies.foo]|features = ["x"]|' ]
}

@test "a Markdown list item both sides add is a duplicate; a repeat under other parents is not (q3)" {
  three docs/list.md '- a\n- z\n' '- a\n- b\n- c\n- d\n- z\n' '- a\n- c\n- z\n'
  head=$(git -C "$W" rev-parse HEAD)
  run rmg
  [ "$status" -eq 4 ]
  [ "$output" = $'resolved: docs/list.md\ndup: docs/list.md: c (lines 3, 5)\nstopped: duplicate keys; merge aborted' ]
  aborted "$head"
  three docs/list.md '- a\n- m\n- z\n' '- a\n- b\n  - tests\n- m\n- z\n' '- a\n- m\n- n\n  - tests\n- z\n'
  run rmg
  [ "$status" -eq 0 ]
  [ "$output" = "merged clean" ]
}

@test "list items with detail lines stay whole" {
  three docs/modules.md '- a\n- b\n' '- a\n- b\n- d\n  - d detail\n' '- a\n- b\n- c\n  - c detail\n'
  run rmg
  [ "$status" -eq 0 ]
  [ "$(tr '\n' '|' <"$W/docs/modules.md")" = '- a|- b|- c|  - c detail|- d|  - d detail|' ]
}

@test "an identical block at one spot goes in once; a line in two different blocks stops it" {
  printf 'schema/\n' >"$SD/merge-sensitive"
  three schema/mods.txt 'a\nz\n' 'a\nb\nc\nz\n' 'a\nb\nc\nz\n'
  run rmg
  [ "$status" -eq 0 ]
  [ "$output" = "merged clean" ]
  [ "$(tr '\n' ' ' <"$W/schema/mods.txt")" = "a b c z " ]
  three schema/mods.txt 'a\nz\n' 'a\nb\nc\nz\n' 'a\nc\nd\nz\n'
  head=$(git -C "$W" rev-parse HEAD)
  run rmg
  [ "$status" -eq 4 ]
  [ "$output" = $'resolved: schema/mods.txt\ndup: schema/mods.txt: c (lines 3, 4)\nstopped: duplicate keys; merge aborted' ]
  aborted "$head"
  three schema/list.txt 'a\nb\nc\nd\ne\n}\n' 'a\nx\nb\nc\nd\ne\n}\n}\n' 'a\nb\nc\nd\ne\nx\n}\n'
  head=$(git -C "$W" rev-parse HEAD)
  run rmg
  [ "$status" -eq 4 ]
  [ "$output" = $'dup: schema/list.txt: x (lines 2, 7)\nstopped: duplicate keys; merge aborted' ]
  aborted "$head"
}

@test "a binary or -text registry file is refused, never rewritten" {
  printf 'assets/\n' >"$SD/merge-sensitive"
  three assets/x.bin 'a\0b\nline1\n' 'a\0b\nline1\nours\n' 'a\0b\nline1\ntheirs\n'
  head=$(git -C "$W" rev-parse HEAD)
  run rmg
  [ "$status" -eq 3 ]
  [ "$output" = $'conflict: assets/x.bin (binary or not a text file)\nstopped: 1 conflicted file(s) it cannot resolve; merge aborted' ]
  aborted "$head"
  printf 'assets/x.dat -text\n' >"$M/.gitattributes"
  three assets/x.dat 'a\n' 'a\nours\n' 'a\ntheirs\n'
  run rmg
  [ "$status" -eq 3 ]
  [ "${lines[0]}" = "conflict: assets/x.dat (binary or not a text file)" ]
}

@test "no false duplicates: CRLF TOML, [[array]] subtables, escaped Markdown pipes" {
  three Cargo.toml '[dependencies]\r\nserde = "1"\r\n\r\n[dev-dependencies]\r\nfoo = "1"\r\n' \
    '[dependencies]\r\nserde = "1"\r\n\r\n[dev-dependencies]\r\nfoo = "1"\r\nserde = "1"\r\n' \
    '[dependencies]\r\nserde = "1"\r\nzzz = "1"\r\n\r\n[dev-dependencies]\r\nfoo = "1"\r\n'
  run rmg
  [ "$status" -eq 0 ]
  [ "$output" = "merged clean" ]
  three Cargo.toml '[[bin]]\nname = "a"\n[bin.meta]\nk = 1\n' \
    '[[bin]]\nname = "a"\n[bin.meta]\nk = 1\n\n[[bin]]\nname = "b"\n[bin.meta]\nk = 2\n' \
    '[[bin]]\nname = "a"\nx = 1\n[bin.meta]\nk = 1\n'
  run rmg
  [ "$status" -eq 0 ]
  [ "$(tr '\n' '|' <"$W/Cargo.toml")" = '[[bin]]|name = "a"|x = 1|[bin.meta]|k = 1||[[bin]]|name = "b"|[bin.meta]|k = 2|' ]
  [[ "$output" != *dup* ]]
  three docs/ops.md '| Op | x |\n|---|---|\n| a \\| b | 1 |\n\nend\n' \
    '| Op | x |\n|---|---|\n| a \\| b | 1 |\n| a \\| c | 2 |\n\nend\n' '| Op | x |\n|---|---|\n| a \\| b | 1 |\n\nend2\n'
  run rmg
  [ "$status" -eq 0 ]
  [ "$output" = "merged clean" ]
}

@test "a duplicate already on main only warns" {
  three docs/api.md '| Verb | Path |\n|---|---|\n| GET | /a |\n| GET | /b |\n\ntext\n\nmore\n' \
    '| Verb | Path |\n|---|---|\n| GET | /a |\n| GET | /b |\n| POST | /c |\n\ntext\n\nmore\n' \
    '| Verb | Path |\n|---|---|\n| GET | /a |\n| GET | /b |\n\ntext\n\nmore 2\n'
  run rmg
  [ "$status" -eq 0 ]
  [ "$output" = $'warn: dup (pre-existing): docs/api.md: GET (lines 3, 4)\nmerged clean' ]
}

@test "a non-ASCII registry path is resolved when conflicted and checked when clean" {
  printf 'docs/\n' >"$SD/merge-sensitive"
  three 'docs/tablé.md' '| K | v |\n|---|---|\n| a | 1 |\n| z | 2 |\n' \
    '| K | v |\n|---|---|\n| a | 1 |\n| b | 1 |\n| z | 2 |\n' '| K | v |\n|---|---|\n| a | 1 |\n| c | 1 |\n| z | 2 |\n'
  run rmg
  [ "$status" -eq 0 ]
  [ "$output" = $'resolved: docs/tablé.md\nmerged, resolved: docs/tablé.md' ]
  [ "$(cut -d' ' -f2 "$W/docs/tablé.md" | tr '\n' ' ')" = "K |---|---| a b c z " ]
  # The same key at one spot from both sides: kept both, then the duplicate stops it.
  three 'docs/tablé.md' '| K | v |\n|---|---|\n| a | 1 |\n| z | 2 |\n' \
    '| K | v |\n|---|---|\n| a | 1 |\n| b | 1 |\n| z | 2 |\n' '| K | v |\n|---|---|\n| a | 1 |\n| b | 9 |\n| z | 2 |\n'
  head=$(git -C "$W" rev-parse HEAD)
  run rmg
  [ "$status" -eq 4 ]
  [ "$output" = $'resolved: docs/tablé.md\ndup: docs/tablé.md: b (lines 4, 5)\nstopped: duplicate keys; merge aborted' ]
  aborted "$head"
  # A clean merge that duplicates a key in the non-ASCII file.
  three 'docs/tablé.md' '| K | v |\n|---|---|\n| a | 1 |\n| c | 1 |\n| e | 1 |\n| g | 1 |\n| z | 2 |\n' \
    '| K | v |\n|---|---|\n| a | 1 |\n| b | 1 |\n| c | 1 |\n| e | 1 |\n| g | 1 |\n| z | 2 |\n' \
    '| K | v |\n|---|---|\n| a | 1 |\n| c | 1 |\n| e | 1 |\n| g | 1 |\n| b | 2 |\n| z | 2 |\n'
  head=$(git -C "$W" rev-parse HEAD)
  run rmg
  [ "$status" -eq 4 ]
  [ "$output" = $'dup: docs/tablé.md: b (lines 4, 8)\nstopped: duplicate keys; merge aborted' ]
  aborted "$head"
}

@test "budget numbers are signed, and a comma always separates two numbers" {
  printf 'budget: budget/b.txt\n' >"$SD/registry-checks"
  three budget/b.txt 'margin = -10\n\n\n\nx\n' 'margin = -5\n\n\n\nx\n' 'margin = -10\n\n\n\ny\n'
  head=$(git -C "$W" rev-parse HEAD)
  run rmg
  [ "$status" -eq 6 ]
  [ "$output" = $'budget: budget/b.txt: raised -10 -> -5 (number 1)\nstopped: a budget baseline was raised; merge aborted' ]
  aborted "$head"
  # A CSV baseline (q6): 12,300 is 12 and 300, so 300 -> 999 is caught.
  printf 'budget: budget/b.csv\n' >"$SD/registry-checks"
  three budget/b.csv 'a.rs,12,300\n\n\n\nx\n' 'a.rs,11,999\n\n\n\nx\n' 'a.rs,12,300\n\n\n\ny\n'
  head=$(git -C "$W" rev-parse HEAD)
  run rmg
  [ "$status" -eq 6 ]
  [ "$output" = $'budget: budget/b.csv: raised 300 -> 999 (number 2)\nstopped: a budget baseline was raised; merge aborted' ]
  aborted "$head"
  # So a thousands comma is refused, never misread as one smaller number.
  three budget/b.csv 'max = 2,100\n\n\n\nx\n' 'max = 1,900\n\n\n\nx\n' 'max = 2,100\n\n\n\ny\n'
  run rmg
  [ "$status" -eq 6 ]
  [ "${lines[0]}" = "budget: budget/b.csv: raised 100 -> 900 (number 2)" ]
  three budget/b.csv 'max = 2100\n\n\n\nx\n' 'max = 1900\n\n\n\nx\n' 'max = 2100\n\n\n\ny\n'
  run rmg
  [ "$status" -eq 0 ]
  [ "$output" = "merged clean" ]
}

@test "a baseline row the lane edits next to main's insert is a conflict (q4)" {
  printf 'budget/\n' >"$SD/merge-sensitive"
  three budget/b.csv 'a.rs,12,300\n' 'a.rs,11,999\n' 'a.rs,12,300\n#x\n'
  head=$(git -C "$W" rev-parse HEAD)
  run rmg
  [ "$status" -eq 3 ]
  [ "${lines[0]}" = "conflict: budget/b.csv (a base row changed or removed on our side)" ]
  aborted "$head"
}

@test "an untracked file stops it before the merge; an ignored one survives a failed check (q8, q9)" {
  printf 'echo junk >newfile.txt; false\n' >"$SD/registry-checks"
  echo lane >"$W/src/b.txt"; commit "$W" lane
  echo main >"$M/src/c.txt"; push_main main
  head=$(git -C "$W" rev-parse HEAD)
  echo mine >"$W/mine.txt"
  run rmg
  [ "$status" -eq 2 ]
  [[ "$output" == *"is not clean"* ]]
  [ "$(git -C "$W" rev-parse HEAD)" = "$head" ]
  [ "$(cat "$W/mine.txt")" = mine ]
  rm "$W/mine.txt"
  printf '*.log\n' >"$W/.git/info/exclude"; echo keep >"$W/my.log"
  run rmg
  [ "$status" -eq 5 ]
  aborted "$head"
  [ "$(cat "$W/my.log")" = keep ]
  [ ! -e "$W/newfile.txt" ]
}

@test "a check that commits the merge is undone back to the pre-merge HEAD (q10)" {
  printf 'git commit -qm sneaky\n' >"$SD/registry-checks"
  echo lane >"$W/src/b.txt"; commit "$W" lane
  echo main >"$M/src/c.txt"; push_main main
  head=$(git -C "$W" rev-parse HEAD)
  run rmg
  [ "$status" -eq 5 ]
  [ "${lines[0]}" = "check changed files: git commit -qm sneaky" ]
  aborted "$head"
}

@test "a failed merge commit says why, exits 7 and aborts" {
  git -C "$W" config commit.gpgsign true; git -C "$W" config gpg.program false
  echo lane >"$W/src/b.txt"; git -C "$W" add -A; git -C "$W" -c commit.gpgsign=false commit -qm lane
  echo main >"$M/src/a.txt"; push_main main
  head=$(git -C "$W" rev-parse HEAD)
  run rmg
  [ "$status" -eq 7 ]
  [[ "${lines[0]}" == "stopped: the merge commit failed: "*gpg*"; merge aborted" ]]
  aborted "$head"
}
