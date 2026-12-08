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
  export SHAFILE="$T/sha"
  # Stub scripts (pr-claim.sh in one test) and a spectra that sees no process in any worktree.
  mkdir "$T/stubs"
  export ORCHESTRATE_SCRIPTS_DIR="$T/stubs"
  stub_spectra
  : >"$T/spectra-cwds"
  printf 'APPROVE_CMD=%s\nAPPROVALS_FILE=approvals/list.json\n' "'cat $T/out.json'" >"$STATE/approval-refresh.env"
  WT="$T/wts/clone/approval-refresh-7"
}
# A rerun reuses the worktree, which must be back at the PR head (the refresh was not pushed).
rewind() { git -C "$WT" reset -q --hard "$(cat "$T/sha")"; }
ar() { run "$SCRIPTS/approval-refresh.sh" --repo o/r --pr 7 --repo-dir "$T/clone" "$@"; }

@test "a truncated list: the complete entries are used and truncated is reported" {
  printf '[{"name":"a","status":"approved"},{"name":"b","status":"unchanged"},{"name":"c","stat' >"$T/out.json"
  ar --cmd "cat $T/out.json; echo x >>approvals/list.json"
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "refreshed truncated #7: 1 of 2 entries rewritten" ]
  [[ "${lines[1]}" == "next: git --literal-pathspecs -C $WT add -- approvals/list.json && git --literal-pathspecs -C $WT commit -m "* ]]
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
  [[ "${lines[1]}" == "next: git --literal-pathspecs -C $WT add -- approvals/list.json && git --literal-pathspecs -C $WT commit -m 'Remove stale approvals"* ]]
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
  [ ! -e "$T/clone/.git/worktrees/approval-refresh-7/approval-refresh.lock" ]
}

@test "an existing worktree for the branch is reused, not recreated" {
  mkdir -p "$T/mine"
  git -C "$T/clone" worktree add -q "$T/mine/feat-tree" feat
  printf '[{"name":"a","status":"approved"}]\n' >"$T/out.json"
  ar
  [ "$status" -eq 0 ]
  [ "${lines[1]}" = "next: git -C $T/mine/feat-tree push origin HEAD:feat" ]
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
  [[ "${lines[0]}" == "failed #7: approve command exit 3: boom"* ]]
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

@test "an active lane row does not block an idle lane (clean worktree, nothing running in it)" {
  git -C "$T/clone" worktree add -q "$T/mine" feat
  printf '%s\tfeat\t5\ta.txt\tlane-x\tactive\n' "$T/mine" >"$STATE/lanes.tsv"
  printf '[{"name":"a","status":"changed"}]\n' >"$T/out.json"
  ar
  [ "$status" -eq 0 ]
  [[ "${lines[0]}" == "refreshed #7: "* ]]
  [ -f "$T/mine/b.txt" ]
}

@test "an active lane with a process working under its worktree is busy and refused" {
  git -C "$T/clone" worktree add -q "$T/mine" feat
  printf '%s\tfeat\t5\ta.txt\tlane-x\tactive\n' "$T/mine" >"$STATE/lanes.tsv"
  printf '9\t%s/sub\n' "$T/mine" >"$T/spectra-cwds"
  mkdir "$T/mine/sub"
  printf '[]\n' >"$T/out.json"
  ar
  [ "$status" -eq 1 ]
  [ "${lines[0]}" = "failed #7: lane $T/mine is busy: a process is working under it" ]
  [ ! -f "$T/mine/b.txt" ]
}

@test "an idle lane with uncommitted changes is refused" {
  git -C "$T/clone" worktree add -q "$T/mine" feat
  printf '%s\tfeat\t5\ta.txt\tlane-x\tactive\n' "$T/mine" >"$STATE/lanes.tsv"
  printf 'dirty\n' >"$T/mine/a.txt"
  printf '[]\n' >"$T/out.json"
  ar
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == *"has uncommitted changes: M a.txt" ]]
}

@test "a worktree that only trails the PR head is fast-forwarded on the next run" {
  printf '[{"name":"a","status":"changed"}]\n' >"$T/out.json"
  ar
  [ "$status" -eq 0 ]
  git -C "$WT" reset -q --hard "$(cat "$T/sha")"
  git -C "$T/clone" checkout -q --detach origin/feat
  printf 'more\n' >"$T/clone/more.txt"
  git -C "$T/clone" add more.txt; git -C "$T/clone" commit -q -m "pr moves"
  git -C "$T/clone" push -q origin HEAD:feat
  git -C "$T/clone" rev-parse HEAD >"$T/sha"
  git -C "$T/clone" checkout -q main
  ar
  [ "$status" -eq 0 ]
  [ -f "$WT/more.txt" ]
}

# The lock (#502) is a kernel flock on <git dir>/approval-refresh.flock.
GD_REL=.git/worktrees/approval-refresh-7

@test "two concurrent runs, default (no wait): exactly one runs the approve command; the lock never shows in git status" {
  printf '[]\n' >"$T/out.json"
  slow="echo ran >>$T/ran; sleep 4; echo '[]'"
  "$SCRIPTS/approval-refresh.sh" --repo o/r --pr 7 --repo-dir "$T/clone" --cmd "$slow" >"$T/one.out" 2>&1 &
  p1=$!
  sleep 2
  "$SCRIPTS/approval-refresh.sh" --repo o/r --pr 7 --repo-dir "$T/clone" --cmd "$slow" >"$T/two.out" 2>&1 &
  p2=$!
  rc1=0; rc2=0
  wait "$p1" || rc1=$?
  wait "$p2" || rc2=$?
  [ "$(wc -l <"$T/ran" | tr -d ' ')" -eq 1 ]
  [ "$rc1" -eq 0 ]
  [ "$rc2" -eq 1 ]
  [ "$(cat "$T/two.out")" = "failed #7: another approval-refresh run is working in $WT" ]
  [ -f "$T/clone/$GD_REL/approval-refresh.flock" ]
  [ ! -e "$T/clone/$GD_REL/approval-refresh.lock" ]
  [ -z "$(git -C "$WT" status --porcelain)" ]
  run env ORCHESTRATE_APPROVAL_REFRESH_WAIT=x "$SCRIPTS/approval-refresh.sh" --repo o/r --pr 7 --repo-dir "$T/clone"
  [ "$status" -eq 2 ]
}

@test "three concurrent runs, 15 rounds: the approve commands never overlap" {
  printf '[]\n' >"$T/out.json"
  ar   # creates the worktree, so the rounds below all reuse it
  [ "$status" -eq 0 ]
  rewind
  # Each run fails after its approve command, so its rollback puts the worktree back at the PR head
  # and every run of every round gets as far as the approve command.
  stub="echo B >>$T/seq; sleep 0.2; echo E >>$T/seq; exit 3"
  export ORCHESTRATE_APPROVAL_REFRESH_WAIT=10   # opt in: each run waits for the others
  for round in $(seq 15); do
    : >"$T/seq"
    for n in 1 2 3; do "$SCRIPTS/approval-refresh.sh" --repo o/r --pr 7 --repo-dir "$T/clone" --cmd "$stub" >"$T/out$n" 2>&1 & done
    wait
    q=$(tr -d '\n' <"$T/seq")
    [ "$q" = BEBEBE ] || { echo "round $round: seq $q"; cat "$T"/out[123]; false; }
    for n in 1 2 3; do grep -q '^failed #7: approve command exit 3' "$T/out$n" || { cat "$T/out$n"; false; }; done
    [ "$(git -C "$WT" rev-parse HEAD)" = "$(cat "$T/sha")" ]
  done
}

@test "a SIGKILLed holder's lock is free at once, though its approve command still runs" {
  printf '[]\n' >"$T/out.json"
  ar
  [ "$status" -eq 0 ]
  rewind
  "$SCRIPTS/approval-refresh.sh" --repo o/r --pr 7 --repo-dir "$T/clone" --cmd "echo \$\$ >$T/started; exec sleep 30" >"$T/one.out" 2>&1 3>&- &
  p=$!
  for _ in $(seq 100); do [ -s "$T/started" ] && break; sleep 0.05; done
  [ -s "$T/started" ]
  kill -9 "$p"; wait "$p" || true
  cmdpid=$(cat "$T/started")
  kill -0 "$cmdpid"   # the approve command outlived its run
  rewind
  ar
  kill "$cmdpid" 2>/dev/null || true
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "unchanged #7: empty list" ]
}

@test "the approve command, and a child it leaves running, never hold the lock" {
  printf '[]\n' >"$T/out.json"
  # fd 9 holds the flock in approval-refresh.sh: the approve command must not have it open.
  ar --cmd "if { : >&9; } 2>/dev/null; then echo open >$T/fd9; fi; sleep 30 >/dev/null 2>&1 3>&- & echo \$! >$T/orphan; echo '[]'"
  [ "$status" -eq 0 ]
  [ ! -e "$T/fd9" ]
  orphan=$(cat "$T/orphan")
  kill -0 "$orphan"   # still running
  if command -v lsof >/dev/null; then
    run lsof -t "$T/clone/$GD_REL/approval-refresh.flock"
    [ -z "$output" ]
  fi
  rewind
  ar
  kill "$orphan" 2>/dev/null || true
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "unchanged #7: empty list" ]
}

@test "an older copy's lock directory is waited on while its holder lives" {
  printf '[]\n' >"$T/out.json"
  ar
  [ "$status" -eq 0 ]
  LK="$T/clone/$GD_REL/approval-refresh.lock"
  sleep 30 &
  live=$!
  mkdir "$LK"; printf '%s\n' "$live" >"$LK/pid"
  touch -t 200001010000 "$LK"   # age does not matter while the pid lives
  rewind
  ar   # the default: refused at once
  [ "$status" -eq 1 ]
  [ "${lines[0]}" = "failed #7: another approval-refresh run (pid $live) is working in $WT" ]
  [ "$(cat "$LK/pid")" = "$live" ]
  ORCHESTRATE_APPROVAL_REFRESH_WAIT=1 ar   # opted in: waited on, then refused
  [ "$status" -eq 1 ]
  [ "${lines[0]}" = "failed #7: another approval-refresh run (pid $live) is working in $WT" ]
  [ -z "$(git -C "$WT" status --porcelain)" ]
  kill "$live"; wait "$live" 2>/dev/null || true
  # No pid file yet, and young: an older copy between its mkdir and its pid write.
  rm -f "$LK/pid"; touch "$LK"
  ORCHESTRATE_APPROVAL_REFRESH_WAIT=1 ar
  [ "$status" -eq 1 ]
  [ "${lines[0]}" = "failed #7: another approval-refresh run is working in $WT (its lock $LK has no pid yet)" ]
  [ -d "$LK" ]
  # A holder that finishes during the wait: the run goes on.
  rmdir "$LK"
  sleep 1 &
  short=$!
  mkdir "$LK"; printf '%s\n' "$short" >"$LK/pid"
  ORCHESTRATE_APPROVAL_REFRESH_WAIT=10 ar
  [ "$status" -eq 0 ]
  [[ "$output" == *"unchanged #7: empty list"* ]]
  [ ! -e "$LK" ]
}

@test "an older copy's lock directory is removed when its holder is dead, its PID reused, or it is pid-less and old" {
  printf '[]\n' >"$T/out.json"
  ar
  [ "$status" -eq 0 ]
  LK="$T/clone/$GD_REL/approval-refresh.lock"
  sleep 0.1 & dead=$!; wait "$dead"
  mkdir "$LK"; printf '%s\n' "$dead" >"$LK/pid"
  rewind
  ar
  [ "$status" -eq 0 ]
  [[ "$output" == *"approval-refresh.sh: removing $LK, an older copy's lock whose holder is gone"* ]]
  [[ "$output" == *$'\n'"unchanged #7: empty list"$'\n'* ]]
  [ ! -e "$LK" ]
  # Alive, but a recorded start time that is not its own: the PID was reused.
  mkdir "$LK"; printf '%s\n' "$$" >"$LK/pid"; printf 'Thu Jan  1 00:00:00 2015\n' >"$LK/start"
  rewind
  ar
  [ "$status" -eq 0 ]
  [ ! -e "$LK" ]
  # No pid file and over 2 minutes old: its maker died before writing it.
  mkdir "$LK"; touch -t 200001010000 "$LK"
  rewind
  ar
  [ "$status" -eq 0 ]
  [ ! -e "$LK" ]
  run ls "$T/clone/$GD_REL"
  [[ "$output" != *stale* ]]
}

@test "a change outside the approvals paths during the run fails with no next line" {
  printf '[{"name":"a","status":"approved"}]\n' >"$T/out.json"
  ar --cmd "cat $T/out.json; echo x >>approvals/list.json; echo junk >stray.txt"
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == "failed #7: worktree changed during the run: "*"?? stray.txt"* ]]
  [ "${#lines[@]}" -eq 1 ]
}

@test "next stages only the approvals file and APPROVALS_DIR, never add -A" {
  printf 'APPROVALS_FILE=approvals/list.json\nAPPROVALS_DIR=shots\n' >"$STATE/approval-refresh.env"
  printf '[{"name":"a","status":"approved"}]\n' >"$T/out.json"
  ar --cmd "cat $T/out.json; mkdir -p shots; echo png >shots/a.png; echo x >>approvals/list.json"
  [ "$status" -eq 0 ]
  [[ "${lines[1]}" == "next: git --literal-pathspecs -C $WT add -- approvals/list.json shots && "* ]]
  [[ "${lines[1]}" != *"add -A"* ]]
}

@test "no APPROVALS_FILE or APPROVALS_DIR configured is refused" {
  rm "$STATE/approval-refresh.env"
  ar --cmd true
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == "failed #7: set APPROVALS_FILE"* ]]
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

@test "the printed commit is path-limited: a file staged beforehand stays out of it" {
  printf '[{"name":"a","status":"approved"}]\n' >"$T/out.json"
  ar --cmd "cat $T/out.json; echo x >>approvals/list.json"
  [ "$status" -eq 0 ]
  next=${lines[1]#next: }
  [[ "$next" == *"commit -m "*" -- approvals/list.json && "* ]]
  printf 'staged\n' >"$WT/staged.txt"
  git -C "$WT" add staged.txt
  run bash -c "$next"
  [ "$status" -eq 0 ]
  [ "$(git -C "$WT" show --name-only --format= HEAD)" = "approvals/list.json" ]
  [ "$(git -C "$WT" diff --cached --name-only)" = "staged.txt" ]
}

@test "a failing approve command puts the worktree back at the PR head, and a rerun works" {
  printf '[]\n' >"$T/out.json"
  ar --cmd 'echo x >>approvals/list.json; exit 3'
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == "failed #7: approve command exit 3"* ]]
  [ "$(git -C "$WT" rev-parse HEAD)" = "$(cat "$T/sha")" ]
  [ -z "$(git -C "$WT" status --porcelain)" ]
  ar --cmd 'echo "[{\"name\":\"a\",\"status\":\"changed\"}]"; echo y >>approvals/list.json'
  [ "$status" -eq 0 ]
  [[ "${lines[0]}" == "refreshed #7: "* ]]
}

@test "unexpected shape, and a change outside the approvals paths, also reset the tree" {
  ar --cmd 'echo "[\"x\"]"; echo y >>approvals/list.json'
  [ "$status" -eq 1 ]
  [ "$(git -C "$WT" rev-parse HEAD)" = "$(cat "$T/sha")" ]
  [ -z "$(git -C "$WT" status --porcelain)" ]
  ar --cmd 'echo "[]"; echo junk >stray.txt'
  [ "$status" -eq 1 ]
  [ "$(git -C "$WT" rev-parse HEAD)" = "$(cat "$T/sha")" ]
}

@test "success keeps the merge commit and the approvals (no reset)" {
  ar --cmd 'echo "[{\"name\":\"a\",\"status\":\"changed\"}]"; echo y >>approvals/list.json'
  [ "$status" -eq 0 ]
  [ "$(git -C "$WT" rev-parse HEAD)" != "$(cat "$T/sha")" ]
  [ -n "$(git -C "$WT" status --porcelain)" ]
}

@test "APPROVALS_DIR only, every entry unchanged: unchanged with the push-only next line" {
  printf 'APPROVALS_DIR=approvals\n' >"$STATE/approval-refresh.env"
  ar --cmd 'echo "[{\"name\":\"a\",\"status\":\"unchanged\"}]"'
  [ "$status" -eq 0 ]
  [[ "${lines[0]}" == "unchanged #7: all 1 entries unchanged (only APPROVALS_DIR is set"* ]]
  [ "${lines[1]}" = "next: git -C $WT push origin HEAD:feat" ]
}

@test "APPROVALS_DIR of ., an absolute path, .. or a link to the worktree root is refused; changed names are listed" {
  for d in . ./ /abs "a/../b" ".."; do
    printf 'APPROVALS_DIR=%s\n' "$d" >"$STATE/approval-refresh.env"
    ar --cmd true
    [ "$status" -eq 1 ]
    [[ "${lines[0]}" == "failed #7: APPROVALS_FILE and APPROVALS_DIR must be paths inside the worktree"* ]]
  done
  git -C "$T/clone" checkout -q --detach origin/feat
  ln -s . "$T/clone/rootlink"
  git -C "$T/clone" add rootlink; git -C "$T/clone" commit -q -m rootlink
  git -C "$T/clone" push -q origin HEAD:feat
  git -C "$T/clone" rev-parse HEAD >"$T/sha"
  git -C "$T/clone" checkout -q main
  printf 'APPROVALS_DIR=rootlink\n' >"$STATE/approval-refresh.env"
  ar --cmd true
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == *"resolves to the worktree root or outside it"* ]]
  printf 'APPROVALS_DIR=shots\n' >"$STATE/approval-refresh.env"
  ar --cmd 'echo "[{\"name\":\"a\",\"status\":\"approved\"}]"; mkdir -p shots; for i in 1 2 3 4 5 6 7; do echo p >shots/$i.png; done'
  [ "$status" -eq 0 ]
  [[ "${lines[0]}" == *"[shots: 7 changed: shots/1.png, shots/2.png, shots/3.png, shots/4.png, shots/5.png, ...]" ]]
}

@test "a lane edit made mid-run survives a failure; the approvals paths are restored" {
  ar --cmd 'echo LANE-WORK >>a.txt; echo x >>approvals/list.json; echo "[]"'
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == "failed #7: worktree changed during the run: "*"nothing outside the approvals paths was touched"* ]]
  grep -q LANE-WORK "$WT/a.txt"
  [ "$(git -C "$WT" status --porcelain)" = " M a.txt" ]
  [ "$(git -C "$WT" rev-parse HEAD)" = "$(cat "$T/sha")" ]
}

@test "a lane edit made mid-run survives an approve-command failure after the merge" {
  ar --cmd 'echo LANE-WORK >>a.txt; exit 3'
  [ "$status" -eq 1 ]
  grep -q LANE-WORK "$WT/a.txt"
  [ "$(git -C "$WT" rev-parse HEAD)" = "$(cat "$T/sha")" ]
}

@test "a commit made mid-run stays on the branch after a failure" {
  ar --cmd 'git commit -q --allow-empty -m "orchestrator commit mid-run"; exit 3'
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == *"HEAD moved during the run"*"left alone"* ]]
  [ "$(git -C "$WT" log -1 --format=%s)" = "orchestrator commit mid-run" ]
}

# git_hook GLOB ACTION: a git first on PATH that runs the shell ACTION once, before the real git, at
# the first call whose arguments match GLOB once $T/armed exists (the approve command creates it).
git_hook() {
  local real; real=$(type -P git)
  cat >"$T/bin/git" <<EOF
#!/usr/bin/env bash
if [[ -e "$T/armed" && ! -e "$T/fired" && "\$*" == $1 ]]; then : >"$T/fired"; $2; fi
exec "$real" "\$@"
EOF
  chmod +x "$T/bin/git"
}

@test "an ordinary failure restores the approvals paths and moves HEAD back" {
  printf 'APPROVE_CMD=true\nAPPROVALS_FILE=approvals/list.json\nAPPROVALS_DIR=approvals\n' >"$STATE/approval-refresh.env"
  ar --cmd 'echo partial >approvals/list.json; echo new >approvals/new.png; exit 3'
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == "failed #7: approve command exit 3: "*"[worktree restored to the PR head"* ]]
  [ "$(cat "$WT/approvals/list.json")" = "{}" ]
  [ ! -e "$WT/approvals/new.png" ]
  [ -z "$(git -C "$WT" status --porcelain)" ]
  [ "$(git -C "$WT" rev-parse HEAD)" = "$(cat "$T/sha")" ]
}

@test "an approvals edit another writer makes after the approve command survives a failure" {
  # The edit lands between the approve command's exit and the failure (at the snapshot after it).
  git_hook "*'status --porcelain -- . :(exclude'*" "echo OTHER-WRITER >>'$WT/approvals/list.json'"
  ar --cmd "touch '$T/armed'; echo partial >approvals/list.json; echo '[\"x\"]'"
  [ "$status" -eq 1 ]
  [ -e "$T/fired" ]
  [[ "${lines[0]}" == "failed #7: unexpected entry shape"* ]]
  [[ "${lines[0]}" == *"approvals paths not restored: they changed after the approve command exited (another writer?)"* ]]
  grep -q OTHER-WRITER "$WT/approvals/list.json"
  [ "$(git -C "$WT" rev-parse HEAD)" = "$(cat "$T/sha")" ]
}

@test "reset --keep refused: the failure line names the merge commit and says to push or reset it" {
  # b.txt came in with the base merge; a lane edits it mid-run, so reset --keep refuses.
  ar --cmd 'echo LANE-WORK >>b.txt; echo "[]"'
  [ "$status" -eq 1 ]
  m=$(git -C "$WT" rev-parse HEAD)
  [ "$m" != "$(cat "$T/sha")" ]
  [[ "${lines[0]}" == *"the merge commit ${m:0:9} stays and every rerun fails until it is pushed (git -C $WT push origin HEAD:feat) or reset (git -C $WT reset --keep $(cat "$T/sha"), after stashing the local edits, not committing them: a commit made now would be reset away too)"* ]]
  grep -q LANE-WORK "$WT/b.txt"
}

@test "a TERM during the rollback does not stop it partway" {
  # The rollback's first restore sends TERM to the script, then is slow.
  git_hook "*'checkout -q HEAD -- '*" 'kill -TERM $PPID; sleep 0.5'
  ar --cmd "touch '$T/armed'; echo partial >approvals/list.json; exit 3"
  [ -e "$T/fired" ]
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == "failed #7: approve command exit 3: "*"[worktree restored to the PR head"* ]]
  [ "$(git -C "$WT" rev-parse HEAD)" = "$(cat "$T/sha")" ]
  [ -z "$(git -C "$WT" status --porcelain)" ]
}

@test "glob and magic values for APPROVALS_FILE or APPROVALS_DIR are refused" {
  for v in '*' ':/' ':(top)x' 'a?b' 'dir[1]'; do
    printf 'APPROVALS_DIR=%s\n' "$v" >"$STATE/approval-refresh.env"
    ar --cmd true
    [ "$status" -eq 1 ]
    [[ "${lines[0]}" == "failed #7: APPROVALS_FILE and APPROVALS_DIR are literal paths"* ]]
    printf 'APPROVALS_FILE=%s\n' "$v" >"$STATE/approval-refresh.env"
    ar --cmd true
    [ "$status" -eq 1 ]
    [[ "${lines[0]}" == "failed #7: APPROVALS_FILE and APPROVALS_DIR are literal paths"* ]]
  done
}

@test "a refusal for uncommitted changes names the modified and untracked paths" {
  git -C "$T/clone" worktree add -q "$T/mine" feat
  printf 'dirty\n' >"$T/mine/a.txt"
  printf 'new\n' >"$T/mine/new.txt"
  ar --cmd true
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == *"has uncommitted changes: M a.txt;?? new.txt"* ]]
}

# #491, models/approval-refresh-rollback: a lane acting in the worktree between the run's git commands.
# These arm git_hook before the run, so it fires at the first matching git call of the script.

@test "a merge git refuses over a lane's staged edit changes nothing: the staged edit stays (#491)" {
  # The lane stages an edit just before the base merge: git refuses it, with no MERGE_HEAD.
  : >"$T/armed"
  git_hook "*' merge --no-edit '*" "echo LANE-WORK >>'$WT/a.txt'; git -C '$WT' add a.txt"
  ar --cmd 'exit 3'
  [ -e "$T/fired" ]
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == "failed #7: merge of origin/main refused, nothing changed: "* ]]
  [ "$(git -C "$WT" diff --cached --name-only)" = "a.txt" ]
  grep -q LANE-WORK "$WT/a.txt"
  [ "$(git -C "$WT" rev-parse HEAD)" = "$(cat "$T/sha")" ]
}

@test "an approvals edit another writer makes before the approve command starts is kept (#491)" {
  # The edit lands after the dirty check, at the base merge; the command (which writes nothing) never runs.
  : >"$T/armed"
  git_hook "*' merge --no-edit '*" "echo OTHER-WRITER >>'$WT/approvals/list.json'"
  ar --cmd "touch '$T/ran'; exit 3"
  [ -e "$T/fired" ]
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == "failed #7: the approvals paths changed after the dirty check, before the approve command ran"* ]]
  [[ "${lines[0]}" == *"approvals paths not restored: they changed after the dirty check"* ]]
  [ ! -e "$T/ran" ]
  grep -q OTHER-WRITER "$WT/approvals/list.json"
  [ "$(git -C "$WT" rev-parse HEAD)" = "$(cat "$T/sha")" ]
}

@test "an approvals edit another writer makes before a conflicting merge is kept (#491)" {
  git -C "$T/clone" checkout -q feat
  printf 'feat side\n' >"$T/clone/b.txt"
  git -C "$T/clone" add b.txt; git -C "$T/clone" commit -q -m "feat b"
  git -C "$T/clone" push -q origin feat
  git -C "$T/clone" checkout -q main
  git -C "$T/clone" rev-parse feat >"$T/sha"
  : >"$T/armed"
  git_hook "*' merge --no-edit '*" "echo OTHER-WRITER >>'$WT/approvals/list.json'"
  ar --cmd 'exit 3'
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == "failed #7: merge of origin/main conflicts (merge aborted, tree clean)"*"approvals paths not restored"* ]]
  grep -q OTHER-WRITER "$WT/approvals/list.json"
  run git -C "$WT" rev-parse -q --verify MERGE_HEAD
  [ "$status" -ne 0 ]
}

@test "a lane commit made just before the base merge stays after a failure (#491)" {
  : >"$T/armed"
  git_hook "*' merge --no-edit '*" "echo LANE-WORK >>'$WT/a.txt'; git -C '$WT' commit -qam 'lane commit'"
  ar --cmd 'exit 3'
  [ -e "$T/fired" ]
  [ "$status" -eq 1 ]
  lane=$(git -C "$WT" rev-parse HEAD)
  [[ "${lines[0]}" == *"[worktree restored to ${lane:0:9}, the commit the base merge was made on"* ]]
  [ "$(git -C "$WT" log -1 --format=%s)" = "lane commit" ]
  [ "$(git -C "$WT" rev-parse HEAD^)" = "$(cat "$T/sha")" ]
  grep -q LANE-WORK "$WT/a.txt"
  [ -z "$(git -C "$WT" status --porcelain)" ]
}

@test "a fast-forward base merge is rolled back to the PR head, not to the base's parent commit (#491)" {
  # The PR head is the base's first commit, two behind origin/main: the merge fast-forwards.
  printf 'three\n' >"$T/clone/c.txt"
  git -C "$T/clone" add c.txt; git -C "$T/clone" commit -q -m "base moves again"
  git -C "$T/clone" push -q origin main
  git -C "$T/clone" push -q -f origin main~2:refs/heads/feat
  git -C "$T/clone" branch -q -D feat
  git -C "$T/clone" rev-parse main~2 >"$T/sha"
  ar --cmd 'exit 3'
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == *"[worktree restored to the PR head $(cut -c1-9 "$T/sha");"* ]]
  [ "$(git -C "$WT" rev-parse HEAD)" = "$(cat "$T/sha")" ]
}

@test "a signal between a conflicted base merge and its abort: the rollback aborts it (#491)" {
  git -C "$T/clone" checkout -q feat
  printf 'feat side\n' >"$T/clone/b.txt"
  git -C "$T/clone" add b.txt; git -C "$T/clone" commit -q -m "feat b"
  git -C "$T/clone" push -q origin feat
  git -C "$T/clone" checkout -q main
  git -C "$T/clone" rev-parse feat >"$T/sha"
  : >"$T/armed"
  git_hook "*'rev-parse -q --verify MERGE_HEAD'" 'kill -TERM $PPID'
  ar --cmd true
  [ -e "$T/fired" ]
  [ "$status" -eq 143 ]
  run git -C "$WT" rev-parse -q --verify MERGE_HEAD
  [ "$status" -ne 0 ]
  [ -z "$(git -C "$WT" status --porcelain)" ]
  [ "$(git -C "$WT" rev-parse HEAD)" = "$(cat "$T/sha")" ]
}

@test "a successful refresh's next line commits only the approvals file, on the run's merge commit (#491)" {
  ar --cmd 'echo "[{\"name\":\"a\",\"status\":\"changed\"}]"; echo y >>approvals/list.json'
  [ "$status" -eq 0 ]
  [[ "${lines[0]}" == "refreshed #7: 1 of 1 entries rewritten" ]]
  next=${lines[1]#next: }
  run bash -c "$next"
  [ "$status" -eq 0 ]
  [ "$(git -C "$WT" show --name-only --format= HEAD)" = "approvals/list.json" ]
  [ "$(git -C "$WT" rev-parse HEAD~1^1)" = "$(cat "$T/sha")" ]
  [ "$(git -C "$WT" rev-parse HEAD~1^2)" = "$(git -C "$T/clone" rev-parse origin/main)" ]
  [ -z "$(git -C "$WT" status --porcelain)" ]
  [ "$(git -C "$T/origin.git" rev-parse feat)" = "$(git -C "$WT" rev-parse HEAD)" ]
}

@test "a lane edit of a cleanly merged file blocks merge --abort: the failure says the merge is still in progress (#491)" {
  # The base also adds c.txt, merged cleanly beside b.txt's conflict; the lane edits c.txt before the abort.
  printf 'three\n' >"$T/clone/c.txt"
  git -C "$T/clone" add c.txt; git -C "$T/clone" commit -q -m "base adds c"
  git -C "$T/clone" push -q origin main
  git -C "$T/clone" checkout -q feat
  printf 'feat side\n' >"$T/clone/b.txt"
  git -C "$T/clone" add b.txt; git -C "$T/clone" commit -q -m "feat b"
  git -C "$T/clone" push -q origin feat
  git -C "$T/clone" checkout -q main
  git -C "$T/clone" rev-parse feat >"$T/sha"
  : >"$T/armed"
  git_hook "*'rev-parse -q --verify MERGE_HEAD'" "echo LANE-WORK >>'$WT/c.txt'"
  ar --cmd true
  [ -e "$T/fired" ]
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == "failed #7: merge of origin/main conflicts ("*") and merge --abort refused (error: Entry 'c.txt' not uptodate"* ]]
  [[ "${lines[0]}" == *"the merge of origin/main is still in progress in $WT (merge --abort refused: a local edit blocks it)"*"then git -C $WT merge --abort"* ]]
  git -C "$WT" rev-parse -q --verify MERGE_HEAD
  grep -q LANE-WORK "$WT/c.txt"
}

@test "a second TERM before the rollback's own trap does not end the EXIT trap: the rollback completes (#491)" {
  # The first TERM comes as the approve command exits (topterm: to the outermost process running this
  # test's script, its own subshells run it too); cleanup's rm, before rollback's trap '', sends a second.
  real_rm=$(type -P rm)
  printf '%s\n' '#!/usr/bin/env bash' \
    "p=\$PPID top=''; while [[ \$p -gt 1 ]]; do [[ \$(ps -o command= -p \$p) != *'approval-refresh.sh --repo o/r --pr 7 --repo-dir $T/clone '* ]] || top=\$p; p=\$(ps -o ppid= -p \$p | tr -d ' '); done; kill -TERM \$top" >"$T/bin/topterm"
  printf '%s\n' '#!/usr/bin/env bash' \
    "if [[ -e '$T/fired' ]]; then :; elif [[ -e '$T/armed' && \"\$*\" == *approval-refresh.* ]]; then : >'$T/fired'; kill -TERM \$PPID; fi" \
    "exec '$real_rm' \"\$@\"" >"$T/bin/rm"
  chmod +x "$T/bin/topterm" "$T/bin/rm"
  ar --cmd "touch '$T/armed'; echo partial >approvals/list.json; topterm"
  [ -e "$T/fired" ]
  [ "$status" -eq 143 ]
  [ "$(git -C "$WT" rev-parse HEAD)" = "$(cat "$T/sha")" ]
  run git -C "$WT" rev-parse -q --verify MERGE_HEAD
  [ "$status" -ne 0 ]
  [ "$(cat "$WT/approvals/list.json")" = "{}" ]
  [ -z "$(git -C "$WT" status --porcelain)" ]
}

@test "origin/<base> moving after the merge does not change the rollback: HEAD goes back to the PR head (#491)" {
  # Another script fetches in the shared repo just after the merge: origin/main moves to a new base commit.
  moved=$(git -C "$T/clone" commit-tree -p origin/main -m "base moves meanwhile" "origin/main^{tree}")
  real=$(type -P git)
  printf '%s\n' '#!/usr/bin/env bash' \
    "if [[ \"\$*\" == *' merge --no-edit '* ]]; then : >'$T/merging'; fi" \
    "if [[ -e '$T/fired' ]]; then :; elif [[ -e '$T/merging' && \"\$*\" == *' rev-parse HEAD' ]]; then : >'$T/fired'; '$real' -C '$T/clone' update-ref refs/remotes/origin/main $moved; fi" \
    "exec '$real' \"\$@\"" >"$T/bin/git"
  chmod +x "$T/bin/git"
  ar --cmd 'exit 3'
  [ -e "$T/fired" ]
  [ "$status" -eq 1 ]
  [ "$(git -C "$T/clone" rev-parse origin/main)" = "$moved" ]
  [[ "${lines[0]}" == "failed #7: approve command exit 3"*"[worktree restored to the PR head $(cut -c1-9 "$T/sha");"* ]]
  [ "$(git -C "$WT" rev-parse HEAD)" = "$(cat "$T/sha")" ]
}
