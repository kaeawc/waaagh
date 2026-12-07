#!/usr/bin/env bats
# approval-refresh.sh (#441): refresh an approval-file gate's approvals after the base moved. Real
# temp git repos (an origin, a clone, PR head and base branches); gh is a stub that answers the one
# PR read. Run: bats approval-refresh.bats

setup() {
  BATS_TEST_TMPDIR=$(cd "$BATS_TEST_TMPDIR" && pwd -P)
  load test_helper
  hermetic_git
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  T=$BATS_TEST_TMPDIR
  export ORCHESTRATE_STATE_DIR="$T/state" ORCHESTRATE_READ_SLEEP=0 WAAAGH_WORKTREE_HOME="$T/wts" PATH="$T/bin:$PATH"
  unset ORCHESTRATE_WORKTREE_ROOT
  STATE="$ORCHESTRATE_STATE_DIR/o__r"; mkdir -p "$STATE" "$T/bin"
  git init -q --bare "$T/origin.git"
  git clone -q "$T/origin.git" "$T/clone" 2>/dev/null
  git -C "$T/clone" checkout -q -b main
  printf 'one\n' >"$T/clone/a.txt"
  git -C "$T/clone" add a.txt; git -C "$T/clone" commit -q -m base
  git -C "$T/clone" push -q origin main
  git -C "$T/clone" checkout -q -b feat
  mkdir "$T/clone/approvals"; printf '{}\n' >"$T/clone/approvals/list.json"
  git -C "$T/clone" add -A; git -C "$T/clone" commit -q -m feat
  git -C "$T/clone" push -q origin feat
  git -C "$T/clone" checkout -q main
  # The base moves on after the PR was approved.
  printf 'two\n' >"$T/clone/b.txt"
  git -C "$T/clone" add b.txt; git -C "$T/clone" commit -q -m "base moves"
  git -C "$T/clone" push -q origin main
  cat >"$T/bin/gh" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  "api repos/o/r/pulls/7 --jq "*) printf 'open\tfeat\tmain\t%s\to/r\n' "$(cat "$SHAFILE")" ;;
  "api repos/o/r/pulls/8 --jq "*) printf 'open\tfeat\tmain\t%s\tother/fork\n' "$(cat "$SHAFILE")" ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
STUB
  chmod +x "$T/bin/gh"
  git -C "$T/clone" rev-parse origin/feat >"$T/sha"
  export SHAFILE="$T/sha" LCALLS="$T/lane-calls"
  # lane-claim.sh is a stub: it records its calls (the real one reads the open PRs from GitHub).
  mkdir "$T/stubs"
  printf '#!/bin/sh\necho "lane-claim $*" >>"$LCALLS"\n' >"$T/stubs/lane-claim.sh"
  chmod +x "$T/stubs/lane-claim.sh"
  export ORCHESTRATE_SCRIPTS_DIR="$T/stubs"
  printf 'APPROVE_CMD=%s\nAPPROVALS_FILE=approvals/list.json\n' "'cat $T/out.json'" >"$STATE/approval-refresh.env"
  WT="$T/wts/clone/approval-refresh-7"
}
# A rerun reuses the worktree, which must be back at the PR head (the refresh was not pushed).
rewind() { git -C "$WT" reset -q --hard "$(cat "$T/sha")"; }
ar() { run "$SCRIPTS/approval-refresh.sh" --repo o/r --pr 7 --repo-dir "$T/clone" "$@"; }

@test "a truncated list: the complete entries are used and truncated is reported" {
  printf '[{"name":"a","status":"approved"},{"name":"b","status":"unchanged"},{"name":"c","stat' >"$T/out.json"
  ar
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "refreshed truncated #7: 1 of 2 entries rewritten" ]
  [[ "${lines[1]}" == "next: git -C $WT add -A && "* ]]
  [ -f "$WT/approvals/list.json" ]
}

@test "a truncated list of unchanged entries keeps the approvals file" {
  printf '[{"name":"a","status":"unchanged"},{"name":"b","status":"unchanged"},{"na' >"$T/out.json"
  ar
  [ "$status" -eq 0 ]
  [[ "$output" == "unchanged truncated #7: all 2 complete entries unchanged"* ]]
  [ -f "$WT/approvals/list.json" ]
}

@test "a list cut before its first entry completes fails" {
  printf '[{"name":"a","sta' >"$T/out.json"
  ar
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == "failed truncated #7: the list was cut"* ]]
}

@test "all entries unchanged: the approvals file is removed and stale-removed is reported" {
  printf 'log noise\n[{"name":"a","status":"unchanged"},{"name":"b","status":"unchanged"}]\n' >"$T/out.json"
  ar
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "stale-removed #7: all 2 entries unchanged: removed approvals/list.json" ]
  [[ "${lines[1]}" == "next: git -C $WT add -A && git -C $WT commit -m 'Remove stale approvals"* ]]
  [ ! -e "$WT/approvals/list.json" ]
  [ -f "$WT/b.txt" ]
}

@test "a changed entry: refreshed, the approvals file stays, nothing is committed" {
  printf '[{"name":"a","status":"changed"},{"name":"b","status":"unchanged"}]\n' >"$T/out.json"
  ar
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "refreshed #7: 1 of 2 entries rewritten" ]
  [ -f "$WT/approvals/list.json" ]
  [ "$(git -C "$WT" log -1 --format=%s)" != "Refresh approvals after merging main" ]
}

@test "--cmd wins over the config" {
  printf '[{"name":"a","status":"approved"}]\n' >"$T/other.json"
  ar --cmd "cat $T/other.json"
  [ "${lines[0]}" = "refreshed #7: 1 of 1 entries rewritten" ]
}

@test "with no worktree for the branch, one is created at the wt-root path" {
  printf '[]\n' >"$T/out.json"
  ar
  [ "$status" -eq 0 ]
  [ "$(git -C "$WT" rev-parse --abbrev-ref HEAD)" = feat ]
  [ -f "$WT/a.txt" ]
  grep -q "^lane-claim add --repo o/r --worktree $WT --branch feat --files .approval-refresh/pr-7 --agent approval-refresh$" "$LCALLS"
  grep -q "^lane-claim set --repo o/r --worktree $WT --status done$" "$LCALLS"
}

@test "an existing worktree for the branch is reused, not recreated" {
  mkdir -p "$T/mine"
  git -C "$T/clone" worktree add -q "$T/mine/feat-tree" feat
  printf '[{"name":"a","status":"approved"}]\n' >"$T/out.json"
  ar
  [ "$status" -eq 0 ]
  [[ "${lines[1]}" == "next: git -C $T/mine/feat-tree add -A"* ]]
  [ ! -e "$WT" ]
  [ -f "$T/mine/feat-tree/b.txt" ]
  [ "$(git -C "$T/clone" worktree list --porcelain | grep -c 'branch refs/heads/feat$')" -eq 1 ]
}

@test "a base-merge conflict aborts the merge, leaves the tree clean and fails" {
  git -C "$T/clone" checkout -q feat
  printf 'feat side\n' >"$T/clone/b.txt"
  git -C "$T/clone" add b.txt; git -C "$T/clone" commit -q -m "feat b"
  git -C "$T/clone" push -q origin feat
  git -C "$T/clone" checkout -q main
  git -C "$T/clone" rev-parse feat >"$T/sha"
  printf '[{"name":"a","status":"approved"}]\n' >"$T/out.json"
  ar
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == "failed #7: merge of origin/main conflicts (merge aborted, tree clean)"* ]]
  [ -z "$(git -C "$WT" status --porcelain)" ]
  [ ! -e "$WT/.git/MERGE_HEAD" ]
  run git -C "$WT" rev-parse -q --verify MERGE_HEAD
  [ "$status" -ne 0 ]
}

@test "a failing approve command fails with its exit code" {
  ar --cmd 'echo boom >&2; exit 3'
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == "failed #7: approve command exit 3: boom" ]]
}

@test "no approve command, a fork head, and a missing --pr are refused" {
  rm "$STATE/approval-refresh.env"
  ar
  [ "$status" -eq 1 ]
  [[ "$output" == "failed #7: no approve command"* ]]
  run "$SCRIPTS/approval-refresh.sh" --repo o/r --pr 8 --repo-dir "$T/clone" --cmd true
  [ "$status" -eq 1 ]
  [[ "$output" == *"the head branch is in other/fork"* ]]
  run "$SCRIPTS/approval-refresh.sh" --repo o/r
  [ "$status" -eq 2 ]
}

@test "--dry-run says what it would do and changes nothing" {
  ar --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == "dry-run #7: worktree: create $WT; merge origin/main into feat; run: cat "* ]]
  [ ! -e "$WT" ]
}

@test "a local branch ahead of the PR head fails and changes nothing" {
  git -C "$T/clone" checkout -q feat
  printf 'wip\n' >"$T/clone/wip.txt"
  git -C "$T/clone" add wip.txt; git -C "$T/clone" commit -q -m "unpushed wip"
  git -C "$T/clone" checkout -q main
  printf '[]\n' >"$T/out.json"
  ar
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == "failed #7: local branch has commits not on the PR"* ]]
  [ ! -e "$WT" ]
  [ ! -e "$T/lane-calls" ]
}

@test "a reused worktree ahead of the PR head fails" {
  git -C "$T/clone" worktree add -q "$T/mine" feat
  printf 'wip\n' >"$T/mine/wip.txt"
  git -C "$T/mine" add wip.txt; git -C "$T/mine" commit -q -m "unpushed wip"
  printf '[]\n' >"$T/out.json"
  ar
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == "failed #7: local branch has commits not on the PR"* ]]
  [ "$(git -C "$T/mine" log -1 --format=%s)" = "unpushed wip" ]
}

@test "entries that are not {name, status} objects fail and delete nothing" {
  printf '["x","y"]\n' >"$T/out.json"
  ar
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == "failed #7: unexpected entry shape"* ]]
  [ -f "$WT/approvals/list.json" ]
  printf '[{"name":"a"}]\n' >"$T/out.json"
  rewind
  ar
  [[ "${lines[0]}" == "failed #7: unexpected entry shape"* ]]
  [ -f "$WT/approvals/list.json" ]
}

@test "a branch with an active lanes.tsv row is refused; a done row is not" {
  printf '%s\tfeat\t5\ta.txt\tlane-x\tactive\n' "$T/elsewhere" >"$STATE/lanes.tsv"
  printf '[]\n' >"$T/out.json"
  ar
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == "failed #7: branch feat belongs to an active lane (agent lane-x"* ]]
  [ ! -e "$WT" ]
  printf '%s\tfeat\t5\ta.txt\tlane-x\tdone\n' "$T/elsewhere" >"$STATE/lanes.tsv"
  ar
  [ "$status" -eq 0 ]
}

@test "a worktree listed as an active lane is not reused" {
  git -C "$T/clone" worktree add -q "$T/mine" feat
  printf '%s\tother-name\t5\ta.txt\tlane-y\tactive\n' "$T/mine" >"$STATE/lanes.tsv"
  printf '[]\n' >"$T/out.json"
  ar
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == *"belongs to an active lane (agent lane-y"* ]]
}

@test "a fresh PR claim by another orchestrator refuses the refresh" {
  printf '#!/bin/sh\necho "held owner=bot age=3 fresh=yes mine=no"\n' >"$T/stubs/pr-claim.sh"
  chmod +x "$T/stubs/pr-claim.sh"
  printf '[]\n' >"$T/out.json"
  ar
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == "failed #7: PR 7 is claimed by another orchestrator"* ]]
  [ ! -e "$WT" ]
}

@test "an APPROVALS_FILE that is a symlink, a directory or leaves the tree deletes nothing" {
  printf '[{"name":"a","status":"unchanged"}]\n' >"$T/out.json"
  mkdir "$T/outside"; printf 'x\n' >"$T/outside/list.json"
  # A committed symlinked directory pointing outside the worktree.
  git -C "$T/clone" checkout -q feat
  ln -s "$T/outside" "$T/clone/linkdir"
  ln -s approvals/list.json "$T/clone/linkfile"
  git -C "$T/clone" add -A; git -C "$T/clone" commit -q -m links; git -C "$T/clone" push -q origin feat
  git -C "$T/clone" checkout -q main
  git -C "$T/clone" rev-parse origin/feat >/dev/null
  git -C "$T/clone" fetch -q origin feat
  git -C "$T/clone" rev-parse origin/feat >"$T/sha"
  printf 'APPROVALS_FILE=linkdir/list.json\n' >"$STATE/approval-refresh.env"
  ar --cmd "cat $T/out.json"
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == *"resolves outside the worktree"* ]]
  [ -f "$T/outside/list.json" ]
  rewind
  printf 'APPROVALS_FILE=linkfile\n' >"$STATE/approval-refresh.env"
  ar --cmd "cat $T/out.json"
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == *"symlink or directory"* ]]
  [ -f "$WT/approvals/list.json" ]
  rewind
  printf 'APPROVALS_FILE=approvals\n' >"$STATE/approval-refresh.env"
  ar --cmd "cat $T/out.json"
  [ "$status" -eq 1 ]
  [ -d "$WT/approvals" ]
  rewind
  printf 'APPROVALS_FILE=../x\n' >"$STATE/approval-refresh.env"
  ar --cmd "cat $T/out.json"
  [ "$status" -eq 1 ]
}

@test "log lines before the list, even ones starting with a bracket, are skipped" {
  printf '[INFO] building\nplain noise\n[{"name":"a","status":"unchanged"}]\n' >"$T/out.json"
  ar
  [ "$status" -eq 0 ]
  [[ "${lines[0]}" == "stale-removed #7: "* ]]
}

@test "text after a complete list is not truncation" {
  printf '[{"name":"a","status":"unchanged"}]\ndone in 3s\n' >"$T/out.json"
  ar
  [ "$status" -eq 0 ]
  [[ "${lines[0]}" == "stale-removed #7: "* ]]
}
