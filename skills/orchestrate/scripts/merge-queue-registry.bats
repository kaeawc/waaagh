#!/usr/bin/env bats
# merge-queue.sh's base merge and registry-merge.sh (#560): a conflict only in registry files
# (merge-sensitive patterns) is merged by registry-merge.sh after regen-merge.sh refuses it; a
# refusal parks the item with registry-merge's reason; anything else keeps today's path. Real git
# against a local bare origin, stubbed gh; registry-merge.sh runs through a spy that logs each call.
# Run: bats scripts/merge-queue-registry.bats

load merge_queue_setup

# The spy: ORCHESTRATE_SCRIPTS_DIR overrides registry-merge.sh only. It logs its arguments, then
# exits $FX/registry-rc (printing a `stopped:` line) when that file exists, else runs the real one.
spy() {
  mkdir -p "$BATS_TEST_TMPDIR/spy"
  cat >"$BATS_TEST_TMPDIR/spy/registry-merge.sh" <<SPY
#!/usr/bin/env bash
echo "\$*" >>"$FX/registry-calls"
if [[ -f "$FX/registry-rc" ]]; then echo "stopped: spy says no"; exit "\$(<"$FX/registry-rc")"; fi
exec "$SCRIPTS/registry-merge.sh" "\$@"
SPY
  chmod +x "$BATS_TEST_TMPDIR/spy/registry-merge.sh"
  export ORCHESTRATE_SCRIPTS_DIR="$BATS_TEST_TMPDIR/spy"
  # pr-merge.sh's merge-sensitive reads: the PR's files (the pushed branch's diff from main), its
  # base branch, and how far behind main it is (never: the queue merged main in).
  mv "$BATS_TEST_TMPDIR/bin/gh" "$BATS_TEST_TMPDIR/bin/gh-base"
  cat >"$BATS_TEST_TMPDIR/bin/gh" <<GH
#!/usr/bin/env bash
case "\$*" in
  *"pulls/5/files"*) echo "\$*" >>"$FX/calls"
    git -C "$BATS_TEST_TMPDIR/origin.git" diff --name-only "refs/heads/main...refs/heads/\$(<"$FX/branch")" ;;
  "api repos/o/r/pulls/5 "*) echo "\$*" >>"$FX/calls"; echo main ;;
  "api repos/o/r/compare/"*) echo "\$*" >>"$FX/calls"; echo 0 ;;
  *) exec "$BATS_TEST_TMPDIR/bin/gh-base" "\$@" ;;
esac
GH
  chmod +x "$BATS_TEST_TMPDIR/bin/gh"
}
# on_main PATH CONTENT (printf %b): commit PATH on main through the seed clone and push it.
on_main() {
  mkdir -p "$(dirname "$BATS_TEST_TMPDIR/seed/$1")"
  printf '%b' "$2" >"$BATS_TEST_TMPDIR/seed/$1"
  git -C "$BATS_TEST_TMPDIR/seed" add -A
  git -C "$BATS_TEST_TMPDIR/seed" commit -qm "main $1"
  git -C "$BATS_TEST_TMPDIR/seed" push -q origin HEAD:main
}
# on_lane ID PATH CONTENT (printf %b): commit PATH on the item's branch.
on_lane() {
  mkdir -p "$(dirname "$BATS_TEST_TMPDIR/$1/$2")"
  printf '%b' "$3" >"$BATS_TEST_TMPDIR/$1/$2"
  git -C "$BATS_TEST_TMPDIR/$1" add -A
  git -C "$BATS_TEST_TMPDIR/$1" commit -qm "lane $2"
}
# registry_conflict ID LANE_ROWS MAIN_ROWS: reg/list.txt is `alpha zulu` on main, then the item
# and main each change it (a row inserted after alpha resolves; an edited zulu does not).
registry_conflict() {
  on_main reg/list.txt 'alpha\nzulu\n'
  wt "$1"
  on_lane "$1" reg/list.txt "$2"
  on_main reg/list.txt "$3"
}
sensitive() { mkdir -p "$ORCHESTRATE_STATE_DIR/o__r"; printf '%s\n' "$@" >"$ORCHESTRATE_STATE_DIR/o__r/merge-sensitive"; }
reason() { sed -n 2p "$ORCHESTRATE_STATE_DIR/o__r/merge-queue/$1.outcome"; }
calls() { cat "$FX/registry-calls" 2>/dev/null || true; }

@test "a registry-only conflict is merged by registry-merge.sh and the item proceeds to merged" {
  spy
  sensitive '# registries' 'reg/'
  registry_conflict a 'alpha\nbravo\nzulu\n' 'alpha\ncharlie\nzulu\n'
  enqueue a
  run mqr run-once
  [ "$status" -eq 0 ]
  [ "$(outcome a)" = merged ]
  [ "$(calls)" = "--repo o/r --worktree $BATS_TEST_TMPDIR/a --base main" ]
  [ "$(git -C "$BATS_TEST_TMPDIR/origin.git" show refs/heads/a:reg/list.txt)" = $'alpha\nbravo\ncharlie\nzulu' ]
  grep -q '^merged, resolved: reg/list.txt$' "$ORCHESTRATE_STATE_DIR/o__r/merge-queue/logs/a.log"
  grep -q "pr merge 5 --repo o/r --squash --match-head-commit $(git -C "$BATS_TEST_TMPDIR/origin.git" rev-parse refs/heads/a)$" "$FX/calls"
}

@test "a registry conflict registry-merge.sh refuses parks the item with its reason, the branch unchanged" {
  spy
  export ORCHESTRATE_MERGE_SENSITIVE='nothing/*,reg/*.txt'
  # name | lane rows | main rows | registry-checks | reason substring
  while IFS='|' read -r name lane main checks why; do
    rm -rf "$ORCHESTRATE_STATE_DIR"
    : >"$FX/registry-calls"
    if [[ -n "$checks" ]]; then mkdir -p "$ORCHESTRATE_STATE_DIR/o__r"; echo "$checks" >"$ORCHESTRATE_STATE_DIR/o__r/registry-checks"; fi
    registry_conflict "$name" "$lane" "$main"
    before=$(git -C "$BATS_TEST_TMPDIR/$name" rev-parse HEAD)
    enqueue "$name"
    run mqr run-once
    [ "$status" -eq 0 ] || { echo "$name: exit $status: $output"; return 1; }
    [ "$(outcome "$name")" = conflict ] || { echo "$name: outcome $(outcome "$name")"; return 1; }
    [[ "$(reason "$name")" == "$why"*"see "* ]] || { echo "$name: reason $(reason "$name")"; return 1; }
    [ "$(wc -l <"$FX/registry-calls" | tr -d ' ')" = 1 ] || { echo "$name: calls $(calls)"; return 1; }
    [ "$(git -C "$BATS_TEST_TMPDIR/$name" rev-parse HEAD)" = "$before" ] || { echo "$name: HEAD moved"; return 1; }
    [ -z "$(git -C "$BATS_TEST_TMPDIR/$name" status --porcelain)" ] || { echo "$name: worktree dirty"; return 1; }
    run git -C "$BATS_TEST_TMPDIR/origin.git" rev-parse -q --verify "refs/heads/$name"
    [ "$status" -ne 0 ] || { echo "$name: pushed"; return 1; }
  done <<'CASES'
edited|alpha\nzulu2\n|alpha\nzulu3\n||registry-merge exit 3: stopped:
check|alpha\nbravo\nzulu\n|alpha\ncharlie\nzulu\n|exit 1|registry-merge exit 5: stopped:
CASES
  run grep -c 'pr merge' "$FX/calls"
  [ "$output" = 0 ]
}

@test "registry-merge.sh failing outside 3-6 (a merge commit it could not make) parks the item as error" {
  spy
  echo 7 >"$FX/registry-rc"
  sensitive 'reg/'
  registry_conflict a 'alpha\nbravo\nzulu\n' 'alpha\ncharlie\nzulu\n'
  enqueue a
  run mqr run-once
  [ "$(outcome a)" = error ]
  [[ "$(reason a)" == "registry-merge exit 7: stopped: spy says no; see "* ]]
}

@test "a conflict in registry and other files keeps today's path: registry-merge.sh is not called" {
  spy
  sensitive 'reg/'
  on_main reg/list.txt 'alpha\nzulu\n'
  wt a f.txt left
  on_lane a reg/list.txt 'alpha\nbravo\nzulu\n'
  on_main reg/list.txt 'alpha\ncharlie\nzulu\n'
  on_main f.txt 'right\n'
  enqueue a
  run mqr run-once
  [ "$(outcome a)" = conflict ]
  [[ "$(reason a)" == "see "* ]]
  [ -z "$(calls)" ]
  [ -z "$(git -C "$BATS_TEST_TMPDIR/a" status --porcelain)" ]
}

@test "no merge-sensitive pattern configured: a registry-shaped conflict never calls registry-merge.sh" {
  spy
  unset ORCHESTRATE_MERGE_SENSITIVE
  registry_conflict a 'alpha\nbravo\nzulu\n' 'alpha\ncharlie\nzulu\n'
  enqueue a
  run mqr run-once
  [ "$(outcome a)" = conflict ]
  [[ "$(reason a)" == "see "* ]]
  [ -z "$(calls)" ]
}

@test "a clean base merge never calls registry-merge.sh, even with registry files configured and touched" {
  spy
  sensitive 'reg/'
  on_main reg/list.txt 'alpha\nzulu\n'
  wt a
  on_lane a reg/list.txt 'alpha\nbravo\nzulu\n'
  on_main other.txt 'moved\n'
  enqueue a
  run mqr run-once
  [ "$(outcome a)" = merged ]
  [ -z "$(calls)" ]
}

@test "a conflicted registry file that is also a generated file is parked as conflict, never row-merged (#576)" {
  spy
  sensitive 'reg/'
  printf '# generated\nreg/gen*.txt\ttrue\n' >"$ORCHESTRATE_STATE_DIR/o__r/generated-files.tsv"
  on_main reg/gen1.txt 'alpha\nzulu\n'
  registry_conflict a 'alpha\nbravo\nzulu\n' 'alpha\ncharlie\nzulu\n'
  on_lane a reg/gen1.txt 'alpha\nbravo\nzulu\n'
  on_main reg/gen1.txt 'alpha\ncharlie\nzulu\n'
  enqueue a
  run mqr run-once
  [ "$status" -eq 0 ]
  [ "$(outcome a)" = conflict ]
  [[ "$(reason a)" == "reg/gen1.txt: a registry file and a generated file, not row-merged without regenerating; see "* ]]
  [ -z "$(calls)" ]
  [ -z "$(git -C "$BATS_TEST_TMPDIR/a" status --porcelain)" ]
}

@test "git merge-tree's errors go to the item's log, not the terminal (#576)" {
  spy
  sensitive 'reg/'
  registry_conflict a 'alpha\nbravo\nzulu\n' 'alpha\ncharlie\nzulu\n'
  enqueue a
  real=$(command -v git)
  printf '#!/usr/bin/env bash\nfor x in "$@"; do [[ "$x" != merge-tree ]] || { echo "fatal: merge-tree spy" >&2; exit 128; }; done\nexec %s "$@"\n' "$real" >"$BATS_TEST_TMPDIR/bin/git"
  chmod +x "$BATS_TEST_TMPDIR/bin/git"
  run mqr run-once
  rm "$BATS_TEST_TMPDIR/bin/git"
  [ "$status" -eq 0 ]
  [ "$(outcome a)" = conflict ]
  [[ "$output" != *"merge-tree spy"* ]]
  grep -q '^fatal: merge-tree spy$' "$ORCHESTRATE_STATE_DIR/o__r/merge-queue/logs/a.log"
  [ -z "$(calls)" ]
}

@test "generated globs: ** crosses directories and ? matches one character; * stays within one (#578 review)" {
  spy
  sensitive 'reg/'
  printf 'reg/**/gen?.txt\ttrue\n' >"$ORCHESTRATE_STATE_DIR/o__r/generated-files.tsv"
  on_main reg/sub/gen1.txt 'alpha\nzulu\n'
  wt a
  on_lane a reg/sub/gen1.txt 'alpha\nbravo\nzulu\n'
  on_main reg/sub/gen1.txt 'alpha\ncharlie\nzulu\n'
  enqueue a
  run mqr run-once
  [ "$status" -eq 0 ]
  [ "$(outcome a)" = conflict ]
  [[ "$(reason a)" == "reg/sub/gen1.txt: a registry file and a generated file, not row-merged without regenerating; see "* ]]
  [ -z "$(calls)" ]
  # `*` does not cross the `/`, and `?` is one character: neither glob names the file, so it is row-merged.
  printf 'reg/*.txt\ttrue\nreg/**/gen?x.txt\ttrue\n' >"$ORCHESTRATE_STATE_DIR/o__r/generated-files.tsv"
  run mqr retry a
  run mqr run-once
  [ "$status" -eq 0 ]
  [[ "$(reason a)" != *"a registry file and a generated file"* ]]
  [ -n "$(calls)" ]
}
