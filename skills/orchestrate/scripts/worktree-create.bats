#!/usr/bin/env bats
# worktree-create.sh (#406): the WorktreeCreate / WorktreeRemove hook that puts Claude Code's own
# isolated worktrees under the .noindex lane root (wt-root.sh path NAME) and removes only those.
# Against temp repositories and a temp root. Run: bats worktree-create.bats

bats_require_minimum_version 1.5.0

setup() {
  BATS_TEST_TMPDIR=$(cd "$BATS_TEST_TMPDIR" && pwd -P)
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  T=$BATS_TEST_TMPDIR
  unset ORCHESTRATE_WORKTREE_ROOT
  export HOME="$T/home" WAAAGH_WORKTREE_HOME="$T/home/worktrees.noindex"
  mkdir -p "$HOME"
  # A remote whose default branch is one commit behind the local checkout's HEAD.
  git init -q "$T/src"; git -C "$T/src" commit -q --allow-empty -m init
  git clone -q --bare "$T/src" "$T/origin.git"
  git clone -q "$T/origin.git" "$T/widget"
  M=$T/widget R=$T/home/worktrees.noindex/widget
  git -C "$M" commit -q --allow-empty -m local
}
create() { printf '{"hook_event_name":"WorktreeCreate","cwd":"%s","name":"%s"}' "${2:-$M}" "$1" | "$SCRIPTS/worktree-create.sh" create; }
# nojq_path: $T/nojq, a PATH directory with every command on PATH except jq and python.
nojq_path() {
  local d f n
  mkdir -p "$T/nojq"
  for d in ${PATH//:/ }; do
    for f in "$d"/*; do
      n=${f##*/}
      case "$n" in jq | python3* | python) continue ;; esac
      if [ -x "$f" ] && [ ! -e "$T/nojq/$n" ]; then ln -s "$f" "$T/nojq/$n"; fi
    done
  done
}
remove() { printf '{"hook_event_name":"WorktreeRemove","cwd":"%s","worktree_path":"%s"}' "$M" "$1" | "$SCRIPTS/worktree-create.sh" remove; }

@test "create: prints only the path under the .noindex root, on a new branch from origin/HEAD" {
  run --separate-stderr create bold-oak-a3f2
  [ "$status" -eq 0 ]
  [ "$output" = "$R/bold-oak-a3f2" ]
  [ "$(git -C "$R/bold-oak-a3f2" symbolic-ref --short HEAD)" = worktree-bold-oak-a3f2 ]
  [ "$(git -C "$R/bold-oak-a3f2" rev-parse HEAD)" = "$(git -C "$M" rev-parse origin/HEAD)" ]
  list=$(git -C "$M" worktree list --porcelain)
  [[ $'\n'"$list"$'\n' == *$'\n'"worktree $R/bold-oak-a3f2"$'\n'* ]]
  # From a subdirectory or another worktree of the same repository: the same root.
  mkdir -p "$M/sub"
  run --separate-stderr create two "$M/sub"
  [ "$output" = "$R/two" ]
  run --separate-stderr create three "$R/two"
  [ "$output" = "$R/three" ]
}

@test "create: worktree.baseRef head branches from cwd's HEAD; no origin/HEAD falls back to HEAD" {
  mkdir -p "$M/.claude"
  printf '{"worktree":{"baseRef":"head"}}' >"$M/.claude/settings.local.json"
  run --separate-stderr create h
  [ "$status" -eq 0 ]
  [ "$(git -C "$R/h" rev-parse HEAD)" = "$(git -C "$M" rev-parse HEAD)" ]
  rm "$M/.claude/settings.local.json"
  mkdir -p "$HOME/.claude"; printf '{"worktree":{"baseRef":"head"}}' >"$HOME/.claude/settings.json"
  run --separate-stderr create u
  [ "$(git -C "$R/u" rev-parse HEAD)" = "$(git -C "$M" rev-parse HEAD)" ]
  rm "$HOME/.claude/settings.json"
  git -C "$M" remote set-head origin -d
  run --separate-stderr create n
  [ "$status" -eq 0 ]
  [ "$(git -C "$R/n" rev-parse HEAD)" = "$(git -C "$M" rev-parse HEAD)" ]
}

@test "create: copies the gitignored files .worktreeinclude names, nothing else untracked" {
  printf '.env\n' >"$M/.gitignore"; printf '.env\n' >"$M/.worktreeinclude"
  git -C "$M" add .gitignore .worktreeinclude; git -C "$M" commit -q -m ignore
  echo secret >"$M/.env"; echo scratch >"$M/notes.txt"
  run --separate-stderr create inc
  [ "$status" -eq 0 ]
  [ "$(cat "$R/inc/.env")" = secret ]
  [ ! -e "$R/inc/notes.txt" ]
}

@test "create: ORCHESTRATE_CARGO_SEED=1 seeds the new tree (#451); a failed seed is only a note" {
  mkdir -p "$M/.claude" "$M/scripts"
  printf '{"worktree":{"baseRef":"head"}}' >"$M/.claude/settings.local.json"
  printf '#!/bin/sh\npwd -P >"%s/init-cwd"\nexit "${INIT_RC:-0}"\n' "$T" >"$M/scripts/worktree-init.sh"
  chmod +x "$M/scripts/worktree-init.sh"
  git -C "$M" add scripts && git -C "$M" commit -q -m init-script
  run --separate-stderr create plain
  [ "$status" -eq 0 ]
  [ ! -e "$T/init-cwd" ]
  ORCHESTRATE_CARGO_SEED=1 run --separate-stderr create seeded
  [ "$status" -eq 0 ]
  [ "$output" = "$R/seeded" ]
  [ "$(cat "$T/init-cwd")" = "$R/seeded" ]
  [[ "$stderr" == *"cargo-seed	delegated	$R/seeded	scripts/worktree-init.sh exit 0"* ]]
  INIT_RC=1 ORCHESTRATE_CARGO_SEED=1 run --separate-stderr create failing
  [ "$status" -eq 0 ]
  [ "$output" = "$R/failing" ]
  [[ "$stderr" == *"cargo seed failed (cargo builds cold)"* ]]
}

@test "create: bad names are refused before anything is made" {
  for n in .. a/../b /a a/ a//b ./a -rf . "" 'a\u0007b'; do
    run --separate-stderr create "$n"
    [ "$status" -eq 1 ]
    [[ "$stderr" == *"refusing worktree name"* || "$stderr" == *"has no name"* ]]
    [ -z "$output" ]
  done
  run --separate-stderr create 'a b'
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"not a valid branch name"* ]]
  [ ! -e "$R" ]
  [ "$(git -C "$M" worktree list | wc -l | tr -d ' ')" = 1 ]
}

@test "create: a name with / is stored as + in the directory, the branch keeps the /; remove finds it" {
  run --separate-stderr create feature/auth
  [ "$status" -eq 0 ]
  [ "$output" = "$R/feature+auth" ]
  [ "$(git -C "$R/feature+auth" symbolic-ref --short HEAD)" = worktree-feature/auth ]
  run --separate-stderr remove "$R/feature+auth"
  [ "$status" -eq 0 ]
  [ ! -e "$R/feature+auth" ]
  run git -C "$M" show-ref --verify --quiet refs/heads/worktree-feature/auth
  [ "$status" -ne 0 ]
}

@test "create: its own worktree-<name> tree is reused; a path taken by anything else gets -N, untouched" {
  create again >/dev/null
  echo wip >"$R/again/wip.txt"
  run --separate-stderr create again
  [ "$status" -eq 0 ]
  [ "$output" = "$R/again" ]
  [ "$(cat "$R/again/wip.txt")" = wip ]
  mkdir -p "$R/taken"; echo keep >"$R/taken/file"
  run --separate-stderr create taken
  [ "$status" -eq 0 ]
  [ "$output" = "$R/taken-2" ]
  [ "$(git -C "$R/taken-2" symbolic-ref --short HEAD)" = worktree-taken ]
  [ "$(cat "$R/taken/file")" = keep ]
  # Its -N tree is still its own: reused, and removed by remove.
  run --separate-stderr create taken
  [ "$output" = "$R/taken-2" ]
  run --separate-stderr remove "$R/taken-2"
  [ "$status" -eq 0 ]
  [ ! -e "$R/taken-2" ]
  ln -s /nowhere "$R/dangling"
  run --separate-stderr create dangling
  [ "$status" -eq 0 ]
  [ "$output" = "$R/dangling-2" ]
  [ -L "$R/dangling" ]
  # An orchestrator lane of this repository in the shared root, on its own branch: never adopted,
  # never removed.
  git -C "$M" worktree add -q -b lane-x "$R/lanex"
  run --separate-stderr create lanex
  [ "$status" -eq 0 ]
  [ "$output" = "$R/lanex-2" ]
  [ "$(git -C "$R/lanex" symbolic-ref --short HEAD)" = lane-x ]
  run --separate-stderr remove "$R/lanex"
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"it is on lane-x"* ]]
  [ -d "$R/lanex" ]
  # Another repository's worktree at that path is not this one's either.
  git init -q "$T/other"; git -C "$T/other" commit -q --allow-empty -m o
  git -C "$T/other" worktree add -q -b o "$R/foreign"
  run --separate-stderr create foreign
  [ "$status" -eq 0 ]
  [ "$output" = "$R/foreign-2" ]
  # A kept branch with no worktree is checked out again at its tip.
  git -C "$M" branch worktree-kept HEAD
  run --separate-stderr create kept
  [ "$status" -eq 0 ]
  [ "$(git -C "$R/kept" symbolic-ref --short HEAD)" = worktree-kept ]
  [ "$(git -C "$R/kept" rev-parse HEAD)" = "$(git -C "$M" rev-parse HEAD)" ]
}

@test "create: worktree-<name> checked out elsewhere (.claude/worktrees from before) is reused there" {
  WAAAGH_WORKTREE_HOOK=off create old >/dev/null
  echo wip >"$M/.claude/worktrees/old/wip.txt"
  run --separate-stderr create old
  [ "$status" -eq 0 ]
  [ "$output" = "$M/.claude/worktrees/old" ]
  [ ! -e "$R/old" ]
}

@test "create: worktree-<name> held by a tree that is not there fails as the default does, dropping nothing" {
  create stale >/dev/null
  rm -rf "$R/stale"
  run --separate-stderr create stale
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  [[ "$stderr" == *"git worktree add"*"failed"* ]]
  list=$(git -C "$M" worktree list --porcelain)
  [[ "$list" == *"worktree $R/stale"$'\n'* ]]
}

@test "create: a directory without its .git is not reused" {
  create nogit >/dev/null
  rm "$R/nogit/.git"
  run --separate-stderr create nogit
  [ "$output" != "$R/nogit" ]
  [[ "$stderr" != *"reusing"* ]]
  [ -d "$R/nogit" ]
}

@test "create: .worktreeinclude sorts in C, copies links as links, and a copy failure is only a note" {
  printf '*.env\nlink\n' >"$M/.gitignore"; printf '*.env\nlink\n' >"$M/.worktreeinclude"
  echo b >"$M/B.env"; echo a >"$M/a.env"; echo SECRET >"$T/outside"; ln -s "$T/outside" "$M/link"
  LC_ALL=en_US.UTF-8 run --separate-stderr create inc
  [ "$status" -eq 0 ]
  [ "$(cat "$R/inc/B.env")" = b ]
  [ "$(cat "$R/inc/a.env")" = a ]
  [ -L "$R/inc/link" ]
  [ "$(readlink "$R/inc/link")" = "$T/outside" ]
  # comm failing (GNU comm in a UTF-8 locale did): the worktree is still made and printed.
  mkdir -p "$T/bin"; printf '#!/bin/sh\necho "comm: input is not in sorted order" >&2\nexit 1\n' >"$T/bin/comm"
  chmod +x "$T/bin/comm"
  PATH="$T/bin:$PATH" run --separate-stderr create inc2
  [ "$status" -eq 0 ]
  [ "$output" = "$R/inc2" ]
  [[ "$stderr" == *"not all copied"* ]]
}

@test "create and remove work with neither jq nor python3 on PATH, and with python3 alone" {
  nojq_path
  PATH="$T/nojq" run --separate-stderr bash -c 'command -v jq || command -v python3'
  [ "$status" -ne 0 ]
  mkdir -p "$M/.claude"; printf '{\n  "worktree": { "baseRef": "head" }\n}\n' >"$M/.claude/settings.json"
  PATH="$T/nojq" run --separate-stderr create 'plain/x'
  [ "$status" -eq 0 ]
  [ "$output" = "$R/plain+x" ]
  [ "$(git -C "$R/plain+x" rev-parse HEAD)" = "$(git -C "$M" rev-parse HEAD)" ]
  PATH="$T/nojq" run --separate-stderr remove "$R/plain+x"
  [ "$status" -eq 0 ]
  [ ! -e "$R/plain+x" ]
  PATH="$T/nojq" run --separate-stderr "$SCRIPTS/worktree-create.sh" create <<<'not json'
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"not a JSON object"* ]]
  # python3 without jq reads it as well.
  if py=$(command -v python3); then
    ln -s "$py" "$T/nojq/python3"
    PATH="$T/nojq" run --separate-stderr create 'py/y'
    [ "$status" -eq 0 ]
    [ "$output" = "$R/py+y" ]
    PATH="$T/nojq" run --separate-stderr "$SCRIPTS/worktree-create.sh" create <<<'[1]'
    [ "$status" -eq 1 ]
  fi
}

@test "create: a colocated jj checkout gets a git worktree; outside git or a malformed payload fails clearly" {
  mkdir "$M/.jj"
  run --separate-stderr create jj
  [ "$status" -eq 0 ]
  [ "$output" = "$R/jj" ]
  mkdir -p "$T/plain/.jj"
  run --separate-stderr create x "$T/plain"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"not in a git checkout"* ]]
  run --separate-stderr "$SCRIPTS/worktree-create.sh" create <<<'not json'
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"not a JSON object"* ]]
  [ -z "$output" ]
  run --separate-stderr "$SCRIPTS/worktree-create.sh" remove <<<'[1]'
  [ "$status" -eq 1 ]
  run --separate-stderr "$SCRIPTS/worktree-create.sh" remove <<<'{}'
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"no worktree_path"* ]]
  run "$SCRIPTS/worktree-create.sh" </dev/null
  [ "$status" -eq 2 ]
}

@test "create: WAAAGH_WORKTREE_HOOK=off, or no lane root, uses <repo>/.claude/worktrees; remove takes those too" {
  WAAAGH_WORKTREE_HOOK=off run --separate-stderr create off
  [ "$status" -eq 0 ]
  [ "$output" = "$M/.claude/worktrees/off" ]
  [[ "$stderr" == *"WAAAGH_WORKTREE_HOOK=off"* ]]
  [ "$(git -C "$M/.claude/worktrees/off" symbolic-ref --short HEAD)" = worktree-off ]
  [ "$(git -C "$M/.claude/worktrees/off" rev-parse HEAD)" = "$(git -C "$M" rev-parse origin/HEAD)" ]
  [ ! -e "$R" ]
  # No HOME and no WAAAGH_WORKTREE_HOME: wt-root.sh has no root; fall back, never fail.
  run --separate-stderr env -u HOME -u WAAAGH_WORKTREE_HOME bash -c \
    'printf "{\"cwd\":\"%s\",\"name\":\"nohome\"}" "$1" | "$2/worktree-create.sh" create' _ "$M" "$SCRIPTS"
  [ "$status" -eq 0 ]
  [ "$output" = "$M/.claude/worktrees/nohome" ]
  [[ "$stderr" == *"found no lane root"* ]]
  # A .claude/worktrees linked to .claude/worktrees.noindex (wt-root.sh migrate --dir): the
  # symlink-free path is printed.
  mv "$M/.claude/worktrees" "$M/.claude/worktrees.noindex"; ln -s worktrees.noindex "$M/.claude/worktrees"
  git -C "$M" worktree repair "$M/.claude/worktrees.noindex/off" "$M/.claude/worktrees.noindex/nohome"
  WAAAGH_WORKTREE_HOOK=off run --separate-stderr create linked
  [ "$output" = "$M/.claude/worktrees.noindex/linked" ]
  run --separate-stderr remove "$M/.claude/worktrees/off"
  [ "$status" -eq 0 ]
  [ ! -e "$M/.claude/worktrees.noindex/off" ]
}

@test "remove: deletes its own clean worktree and branch; keeps one with changes" {
  create gone >/dev/null
  run --separate-stderr remove "$R/gone"
  [ "$status" -eq 0 ]
  [ ! -e "$R/gone" ]
  run git -C "$M" show-ref --verify --quiet refs/heads/worktree-gone
  [ "$status" -ne 0 ]
  create dirty >/dev/null
  echo wip >"$R/dirty/wip.txt"
  run --separate-stderr remove "$R/dirty"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *kept* ]]
  [ "$(cat "$R/dirty/wip.txt")" = wip ]
  git -C "$M" show-ref --verify --quiet refs/heads/worktree-dirty
  # A branch with commits of its own stays when its tree goes.
  create ahead >/dev/null
  git -C "$R/ahead" commit -q --allow-empty -m mine
  run --separate-stderr remove "$R/ahead"
  [ "$status" -eq 0 ]
  [ ! -e "$R/ahead" ]
  git -C "$M" show-ref --verify --quiet refs/heads/worktree-ahead
  # Already gone: nothing to do.
  run remove "$R/gone"
  [ "$status" -eq 0 ]
}

@test "remove: a path outside the root, the main checkout or a non-worktree is left alone" {
  mkdir -p "$R"; git -C "$M" worktree add -q -b outside "$T/outside"
  run --separate-stderr remove "$T/outside"
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"not below the lane root"* ]]
  [ -d "$T/outside" ]
  run --separate-stderr remove "$M"
  [ "$status" -eq 0 ]
  [ -d "$M/.git" ]
  mkdir -p "$R/stray"; echo keep >"$R/stray/file"
  run --separate-stderr remove "$R/stray"
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"left $R/stray in place"* ]]
  [ "$(cat "$R/stray/file")" = keep ]
  # A worktree of another repository under this root's name is not this repository's to remove.
  git init -q "$T/other"; git -C "$T/other" commit -q --allow-empty -m o
  git -C "$T/other" worktree add -q -b o "$R/foreign"
  run --separate-stderr remove "$R/foreign"
  [ "$status" -eq 0 ]
  [ -d "$R/foreign" ]
}

@test "the plugin registers both events on this script" {
  ROOT="$(cd "$SCRIPTS/../../.." && pwd)"
  for ev in WorktreeCreate:create WorktreeRemove:remove; do
    jq -e --arg e "${ev%%:*}" --arg c "\${CLAUDE_PLUGIN_ROOT}/skills/orchestrate/scripts/worktree-create.sh ${ev#*:}" \
      '.hooks[$e][].hooks[] | select(.type == "command" and .command == $c)' "$ROOT/hooks/hooks.json" >/dev/null
  done
}

@test "a python3 that cannot run is passed over; the bash reader takes top-level fields only" {
  nojq_path
  printf '#!/bin/sh\necho "xcrun: error: invalid active developer path" >&2\nexit 1\n' >"$T/nojq/python3"
  chmod +x "$T/nojq/python3"
  PATH="$T/nojq" run --separate-stderr create broken-py
  [ "$status" -eq 0 ]
  [ "$output" = "$R/broken-py" ]
  # A "name" nested in another field is not the name.
  j=$(printf '{"cwd":"%s","extra":{"name":"evil"},"list":["name"],"name":"n1"}' "$M")
  PATH="$T/nojq" run --separate-stderr "$SCRIPTS/worktree-create.sh" create <<<"$j"
  [ "$status" -eq 0 ]
  [ "$output" = "$R/n1" ]
  j=$(printf '{"cwd":"%s","extra":{"name":"evil"}}' "$M")
  PATH="$T/nojq" run --separate-stderr "$SCRIPTS/worktree-create.sh" create <<<"$j"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"has no name"* ]]
  # A \u escape: the bash reader says what it needs; jq decodes it.
  j=$(printf '{"cwd":"%s","name":"uni\\u00e9y"}' "$M")
  PATH="$T/nojq" run --separate-stderr "$SCRIPTS/worktree-create.sh" create <<<"$j"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"needs jq or python3"* ]]
  if command -v jq >/dev/null; then
    run --separate-stderr "$SCRIPTS/worktree-create.sh" create <<<"$j"
    [ "$status" -eq 0 ]
    [ "$output" = "$R/uni$(printf '\303\251')y" ]
  fi
}

@test "create never prunes or drops a registration; one at its path, even stale, sends it to -N" {
  mkdir -p "$T/ext"
  git -C "$M" worktree add -q -b lane-ext "$T/ext/lane"
  echo staged >"$T/ext/lane/f"; git -C "$T/ext/lane" add f
  mv "$T/ext/lane" "$T/ext/away"
  run --separate-stderr create foo
  [ "$status" -eq 0 ]
  mv "$T/ext/away" "$T/ext/lane"
  run git -C "$T/ext/lane" status --porcelain
  [ "$status" -eq 0 ]
  [[ "$output" == *"A  f"* ]]
  # A lane in the shared root whose directory is away for a moment: its registration stays, and
  # comes back whole with it.
  mkdir -p "$R"
  git -C "$M" worktree add -q -b lane-zz "$R/zz"
  echo staged >"$R/zz/g"; git -C "$R/zz" add g
  mv "$R/zz" "$T/zz-away"
  run --separate-stderr create zz
  [ "$status" -eq 0 ]
  [ "$output" = "$R/zz-2" ]
  list=$(git -C "$M" worktree list --porcelain)
  [[ "$list" == *"worktree $R/zz"$'\n'* ]]
  mv "$T/zz-away" "$R/zz"
  run git -C "$R/zz" status --porcelain
  [[ "$output" == *"A  g"* ]]
  [ "$(git -C "$R/zz" symbolic-ref --short HEAD)" = lane-zz ]
}

@test "a bare repository with linked worktrees: create and remove both work" {
  git clone -q --bare "$T/origin.git" "$T/bare.git"
  git -C "$T/bare.git" worktree add -q "$T/bw" main
  B=$T/home/worktrees.noindex/bare
  run --separate-stderr create bx "$T/bw"
  [ "$status" -eq 0 ]
  [ "$output" = "$B/bx" ]
  run --separate-stderr remove "$B/bx"
  [ "$status" -eq 0 ]
  [ ! -e "$B/bx" ]
  run git -C "$T/bare.git" show-ref --verify --quiet refs/heads/worktree-bx
  [ "$status" -ne 0 ]
  # The bare repository's own linked worktree is not ours: it is on main.
  run --separate-stderr remove "$T/bw"
  [ "$status" -eq 0 ]
  [ -d "$T/bw" ]
}

@test "the main checkout is never handed out as the worktree, even on worktree-<name>" {
  git -C "$M" checkout -q -b worktree-mm
  run --separate-stderr create mm
  [ "$output" != "$M" ]
  [ "$(git -C "$M" symbolic-ref --short HEAD)" = worktree-mm ]
}

@test "two creates of one name at once: both print the same worktree" {
  for k in 1 2 3 4; do create race >"$T/out$k" 2>/dev/null & done
  wait
  for k in 1 2 3 4; do [ "$(cat "$T/out$k")" = "$R/race" ]; done
  [ "$(git -C "$R/race" symbolic-ref --short HEAD)" = worktree-race ]
}

@test "a create that loses the branch race waits for the winner's tree and reuses it (#611)" {
  # Widen the window git leaves between making worktree-<name> and registering the tree: a `git`
  # first on PATH slows the `git branch` the hook runs to make worktree-<name>, after it succeeds.
  # Unlocked, each loser's add fails on the existing branch, finds no tree to reuse and prints nothing.
  local real
  real=$(git --exec-path)
  mkdir -p "$T/xp"
  printf '#!/bin/bash\nexport GIT_EXEC_PATH=%q\nif [[ "$1" == branch || "$3" == branch ]]; then sleep 0.5; "$GIT_EXEC_PATH/git" "$@" || exit; sleep 2; exit 0; fi\nexec "$GIT_EXEC_PATH/git" "$@"\n' "$real" >"$T/xp/git"
  chmod +x "$T/xp/git"
  for k in 1 2 3; do PATH=$T/xp:$PATH create slow >"$T/out$k" 2>/dev/null & done
  wait
  for k in 1 2 3; do [ "$(cat "$T/out$k")" = "$R/slow" ]; done
  [ "$(git -C "$R/slow" symbolic-ref --short HEAD)" = worktree-slow ]
  [ ! -L "$(git -C "$M" rev-parse --path-format=absolute --git-common-dir)/waaagh-worktree-create.slow.lock" ]
}

# slow_branch: $T/xp/git, a `git` first on PATH whose `git branch` (the hook's own, via PATH)
# waits $1 s first, to hold two creates in the same window.
slow_branch() {
  local real
  real=$(git --exec-path)
  mkdir -p "$T/xp"
  printf '#!/bin/bash\nexport GIT_EXEC_PATH=%q\nif [[ "$1" == branch || "$3" == branch ]]; then sleep %s; fi\nexec "$GIT_EXEC_PATH/git" "$@"\n' "$real" "$1" >"$T/xp/git"
  chmod +x "$T/xp/git"
}

@test "a -N fallback and a create of that literal -N name at once both succeed, apart (#614)" {
  # Path `a` is taken, so create a falls back to a-2, the path a create of the name a-2 wants.
  # Unlocked, one add fails on the other's index.lock, and the failed add removes the other's tree.
  mkdir -p "$R/a"; echo stray >"$R/a/file"
  slow_branch 2
  PATH=$T/xp:$PATH create a >"$T/outa" 2>"$T/erra" & local pa=$!
  PATH=$T/xp:$PATH create a-2 >"$T/outb" 2>"$T/errb" & local pb=$!
  local ra=0 rb=0
  wait "$pa" || ra=$?
  wait "$pb" || rb=$?
  [ "$ra" -eq 0 ]
  [ "$rb" -eq 0 ]
  [ -n "$(cat "$T/outa")" ]
  [ "$(cat "$T/outa")" != "$(cat "$T/outb")" ]
  [ "$(git -C "$(cat "$T/outa")" symbolic-ref --short HEAD)" = worktree-a ]
  [ "$(git -C "$(cat "$T/outb")" symbolic-ref --short HEAD)" = worktree-a-2 ]
  [ "$(git -C "$M" branch --list 'worktree-*' --format='%(refname:short)' | sort | tr '\n' ' ')" = "worktree-a worktree-a-2 " ]
  [ "$(cat "$R/a/file")" = stray ]
  [ -z "$(find "$(git -C "$M" rev-parse --path-format=absolute --git-common-dir)" -maxdepth 1 -name 'waaagh-worktree-create.*')" ]
}

@test "a -N fallback never deadlocks against a create of its own -N name, and leaves no lock (#614)" {
  mkdir -p "$R/a"; echo stray >"$R/a/file"
  slow_branch 2
  PATH=$T/xp:$PATH create a-2 >"$T/outb" 2>/dev/null & local pb=$!
  sleep 0.5
  SECONDS=0
  PATH=$T/xp:$PATH create a >"$T/outa" 2>/dev/null & local pa=$!
  local ra=0 rb=0
  wait "$pa" || ra=$?
  wait "$pb" || rb=$?
  [ "$ra" -eq 0 ]
  [ "$rb" -eq 0 ]
  [ "$SECONDS" -lt 30 ]
  [ "$(cat "$T/outb")" = "$R/a-2" ]
  [ "$(cat "$T/outa")" = "$R/a-3" ]
  [ -z "$(find "$(git -C "$M" rev-parse --path-format=absolute --git-common-dir)" -maxdepth 1 -name 'waaagh-worktree-create.*')" ]
}

# take_a2 MODE: $T/xp/git, a `git` first on PATH that, once, lets another actor take
# $R/a-2 (a stray file in it, so the add there fails). MODE worktree: just before the hook's
# `worktree add` of a-2. MODE branch: just before its `git branch`, and that actor also makes
# worktree-a at the base with a description config.
take_a2() {
  local real
  real=$(git --exec-path)
  mkdir -p "$T/xp"
  cat >"$T/xp/git" <<EOF
#!/bin/bash
export GIT_EXEC_PATH=$real
take() { : >"$T/xp/done"; mkdir -p "$R/a-2"; echo other >"$R/a-2/file"; }
if [[ ! -e "$T/xp/done" && "$1" == worktree && "\$3" == worktree && "\$4" == add && "\$5" == "$R/a-2" ]]; then take; fi
if [[ ! -e "$T/xp/done" && "$1" == branch && "\$3" == branch ]]; then
  take
  "\$GIT_EXEC_PATH/git" -C "$M" branch worktree-a "$(git -C "$M" rev-parse origin/HEAD)"
  "\$GIT_EXEC_PATH/git" -C "$M" config branch.worktree-a.description kept
fi
exec "\$GIT_EXEC_PATH/git" "\$@"
EOF
  chmod +x "$T/xp/git"
}

@test "a -N fallback whose add loses the path to another actor retries at the next -N (#614)" {
  mkdir -p "$R/a"; echo stray >"$R/a/file"
  take_a2 worktree
  PATH=$T/xp:$PATH run --separate-stderr create a
  [ "$status" -eq 0 ]
  [ "$output" = "$R/a-3" ]
  [ "$(git -C "$R/a-3" symbolic-ref --short HEAD)" = worktree-a ]
  [ "$(cat "$R/a-2/file")" = other ]
  [ -z "$(find "$(git -C "$M" rev-parse --path-format=absolute --git-common-dir)" -maxdepth 1 -name 'waaagh-worktree-create.*')" ]
}

@test "a worktree-<name> branch another actor made is kept when the -N retry runs (#614)" {
  mkdir -p "$R/a"; echo stray >"$R/a/file"
  take_a2 branch
  PATH=$T/xp:$PATH run --separate-stderr create a
  [ "$status" -eq 0 ]
  [ "$output" = "$R/a-3" ]
  [ "$(git -C "$R/a-3" symbolic-ref --short HEAD)" = worktree-a ]
  [ "$(git -C "$M" config branch.worktree-a.description)" = kept ]
  [ -z "$(find "$(git -C "$M" rev-parse --path-format=absolute --git-common-dir)" -maxdepth 1 -name 'waaagh-worktree-create.*')" ]
}

@test "a 160-character name and its -N take two different locks (#614)" {
  local name ra=0
  name=$(printf 'x%.0s' $(seq 1 160))
  mkdir -p "$R/$name"; echo stray >"$R/$name/file"
  slow_branch 3
  PATH=$T/xp:$PATH create "$name" >"$T/outa" 2>/dev/null & local pa=$!
  sleep 1.5
  [ "$(find "$(git -C "$M" rev-parse --path-format=absolute --git-common-dir)" -maxdepth 1 -name 'waaagh-worktree-create.*' | wc -l | tr -d ' ')" = 2 ]
  wait "$pa" || ra=$?
  [ "$ra" -eq 0 ]
  [ "$(cat "$T/outa")" = "$R/$name-2" ]
  [ -z "$(find "$(git -C "$M" rev-parse --path-format=absolute --git-common-dir)" -maxdepth 1 -name 'waaagh-worktree-create.*')" ]
}

@test "a single create whose path is taken still gets -2 (#614)" {
  mkdir -p "$R/a"; echo stray >"$R/a/file"
  run --separate-stderr create a
  [ "$status" -eq 0 ]
  [ "$output" = "$R/a-2" ]
  [ "$(git -C "$R/a-2" symbolic-ref --short HEAD)" = worktree-a ]
  [ "$(git -C "$M" branch --list 'worktree-*' --format='%(refname:short)')" = worktree-a ]
}

@test "a lock left by a create that is gone is taken over" {
  local lock
  lock=$(git -C "$M" rev-parse --path-format=absolute --git-common-dir)/waaagh-worktree-create.stale.lock
  # A PID no process has: a child that has exited.
  sh -c 'exit 0' & local dead=$!
  wait "$dead"
  ln -s "$dead" "$lock"
  run --separate-stderr create stale
  [ "$status" -eq 0 ]
  [ "$output" = "$R/stale" ]
  [ ! -L "$lock" ]
}

@test "a live create's lock renamed mid-takeover is put back, and the create still succeeds" {
  # The window the review found: this create reads a dead owner, and before its rename another
  # create takes the stale lock over and makes its own. An mv shim makes that interleaving: on the
  # takeover rename it first swaps in a lock of a live process, as that other create would.
  local lock common realmv apid kpid
  common=$(git -C "$M" rev-parse --path-format=absolute --git-common-dir)
  lock=$common/waaagh-worktree-create.mid.lock
  sh -c 'exit 0' & local dead=$!
  wait "$dead"
  ln -s "$dead" "$lock"
  sleep 30 & apid=$!
  realmv=$(command -v mv)
  mkdir -p "$T/mvbin"
  printf '#!/bin/bash\nif [[ "$2" == *.lock.stale.* ]] && mkdir %q 2>/dev/null; then rm -f "$1"; ln -s %q "$1"; fi\nexec %q "$@"\n' \
    "$T/swapped" "$apid" "$realmv" >"$T/mvbin/mv"
  chmod +x "$T/mvbin/mv"
  # The other create finishes a second after the swap: what holds the lock then is recorded, and
  # it ends (at most 30 s on, sleep 30 ends by itself).
  (for _ in $(seq 300); do if [ -d "$T/swapped" ]; then break; fi; sleep 0.1; done
    sleep 1; readlink "$lock" >"$T/seen" || true; kill "$apid") & kpid=$!
  PATH="$T/mvbin:$PATH" run --separate-stderr create mid
  wait "$kpid" || true
  [ "$status" -eq 0 ]
  [ "$output" = "$R/mid" ]
  [ -d "$T/swapped" ]
  [ "$(cat "$T/seen")" = "$apid" ]
  [ ! -L "$lock" ]
  [ -z "$(find "$common" -maxdepth 1 -name 'waaagh-worktree-create.*')" ]
}

@test "a lock that names no owner is taken over once it is a few seconds old" {
  local lock
  lock=$(git -C "$M" rev-parse --path-format=absolute --git-common-dir)/waaagh-worktree-create.orphan.lock
  mkdir "$lock"
  touch -t 202001010000 "$lock"
  SECONDS=0
  run --separate-stderr create orphan
  [ "$status" -eq 0 ]
  [ "$output" = "$R/orphan" ]
  [ ! -e "$lock" ]
  [ "$SECONDS" -lt 30 ]
}

@test "creates of different names do not wait on each other" {
  # Each create's `git branch` (the hook's own, via PATH) is slowed to 3 s; three in turn take 9 s.
  local real k
  real=$(git --exec-path)
  mkdir -p "$T/xp"
  printf '#!/bin/bash\nexport GIT_EXEC_PATH=%q\nif [[ "$1" == branch || "$3" == branch ]]; then sleep 3; fi\nexec "$GIT_EXEC_PATH/git" "$@"\n' "$real" >"$T/xp/git"
  chmod +x "$T/xp/git"
  SECONDS=0
  for k in 1 2 3; do PATH=$T/xp:$PATH create "par$k" >"$T/out$k" 2>/dev/null & done
  wait
  local took=$SECONDS
  for k in 1 2 3; do [ "$(cat "$T/out$k")" = "$R/par$k" ]; done
  if [[ ":${SHELLOPTS:-}:" != *:xtrace:* ]]; then [ "$took" -lt 8 ]; fi
}

@test "remove takes the trees create put in .claude/worktrees for bare, submodule and separate-git-dir layouts" {
  export WAAAGH_WORKTREE_HOOK=off
  # Bare plus a linked worktree.
  git clone -q --bare "$T/origin.git" "$T/bare.git"
  git -C "$T/bare.git" worktree add -q "$T/bw" main
  run --separate-stderr create b1 "$T/bw"
  [ "$status" -eq 0 ]
  [ "$output" = "$T/bw/.claude/worktrees/b1" ]
  run --separate-stderr remove "$output"
  [ "$status" -eq 0 ]
  [ ! -e "$T/bw/.claude/worktrees/b1" ]
  # --separate-git-dir.
  git init -q --separate-git-dir "$T/sep.git" "$T/sep"; git -C "$T/sep" commit -q --allow-empty -m s
  run --separate-stderr create s1 "$T/sep"
  [ "$status" -eq 0 ]
  [ "$output" = "$T/sep/.claude/worktrees/s1" ]
  run --separate-stderr remove "$output"
  [ "$status" -eq 0 ]
  [ ! -e "$T/sep/.claude/worktrees/s1" ]
  # A submodule checkout.
  git init -q "$T/sub"; git -C "$T/sub" commit -q --allow-empty -m sub
  git -C "$M" -c protocol.file.allow=always submodule add -q "$T/sub" sm
  run --separate-stderr create m1 "$M/sm"
  [ "$status" -eq 0 ]
  [ "$output" = "$M/sm/.claude/worktrees/m1" ]
  run --separate-stderr remove "$output"
  [ "$status" -eq 0 ]
  [ ! -e "$M/sm/.claude/worktrees/m1" ]
}

# stop_rebase DIR: leave DIR detached in a stopped rebase of its branch.
stop_rebase() {
  echo x >"$1/x"; git -C "$1" add x; git -C "$1" commit -q -m x
  run git -C "$1" rebase -x false HEAD~1
  [ "$status" -ne 0 ]
  [ -f "$(git -C "$1" rev-parse --absolute-git-dir)/rebase-merge/head-name" ]
}

@test "a tree stopped mid-rebase of worktree-<name> is reused, in the lane root and at the default location" {
  create rb >/dev/null
  stop_rebase "$R/rb"
  run --separate-stderr create rb
  [ "$status" -eq 0 ]
  [ "$output" = "$R/rb" ]
  WAAAGH_WORKTREE_HOOK=off create rd >/dev/null
  stop_rebase "$M/.claude/worktrees/rd"
  WAAAGH_WORKTREE_HOOK=off run --separate-stderr create rd
  [ "$status" -eq 0 ]
  [ "$output" = "$M/.claude/worktrees/rd" ]
}

@test "at the default location any valid worktree at the path is reused; in the lane root a switched tree is not" {
  WAAAGH_WORKTREE_HOOK=off create db >/dev/null
  git -C "$M/.claude/worktrees/db" switch -q -c feat
  WAAAGH_WORKTREE_HOOK=off run --separate-stderr create db
  [ "$status" -eq 0 ]
  [ "$output" = "$M/.claude/worktrees/db" ]
  git -C "$M/.claude/worktrees/db" switch -q --detach
  WAAAGH_WORKTREE_HOOK=off run --separate-stderr create db
  [ "$output" = "$M/.claude/worktrees/db" ]
  # A plain directory there (its git commands would reach the main checkout) is not a worktree.
  mkdir -p "$M/.claude/worktrees/plain"
  WAAAGH_WORKTREE_HOOK=off run --separate-stderr create plain
  [ "$status" -eq 0 ]
  [ "$output" = "$M/.claude/worktrees/plain-2" ]
  # Known difference in the shared lane root: a switched tree may be a lane, so a fresh -2.
  create sw >/dev/null
  git -C "$R/sw" switch -q -c other
  run --separate-stderr create sw
  [ "$status" -eq 0 ]
  [ "$output" = "$R/sw-2" ]
  [ "$(git -C "$R/sw" symbolic-ref --short HEAD)" = other ]
}

