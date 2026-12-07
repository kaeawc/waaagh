#!/usr/bin/env bats
# main-sync.sh (#446): fast-forward the owner's main checkout after a merge, in temp repos.
# Run: bats main-sync.bats

setup() {
  BATS_TEST_TMPDIR=$(cd "$BATS_TEST_TMPDIR" && pwd -P)
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  O="$BATS_TEST_TMPDIR/origin.git" M="$BATS_TEST_TMPDIR/main" U="$BATS_TEST_TMPDIR/up"
  git init -q --bare "$O"
  git clone -q "$O" "$M" 2>/dev/null
  printf 'a\n' >"$M/f"; git -C "$M" add f; git -C "$M" commit -qm init; git -C "$M" push -q origin HEAD:main
  git -C "$O" symbolic-ref HEAD refs/heads/main
  git clone -q "$O" "$U" 2>/dev/null
  export GIT_TERMINAL_PROMPT=1   # the script must set it to 0 itself
}

# land FILE CONTENT: a commit on main from the other checkout, pushed.
land() {
  mkdir -p "$(dirname "$U/$1")"; printf '%s\n' "$2" >"$U/$1"; git -C "$U" add -A; git -C "$U" commit -qm "land $1"
  git -C "$U" push -q origin HEAD:main
}
# mkold PID [START]: an older main-sync's lock directory held by PID, started at START (default:
# PID's own start time, as that version recorded it).
mkold() {
  mkdir "$M/.git/main-sync.lock"
  echo "$1" >"$M/.git/main-sync.lock/pid"
  local st=""
  if [ -z "${2:-}" ]; then
    if [ -r "/proc/$1/stat" ]; then st=$(cat "/proc/$1/stat"); st=${st##*) }; st=$(awk '{ print $20 }' <<<"$st")
    else st=$(LC_ALL=C TZ=UTC0 ps -o lstart= -p "$1" | awk '{ $1 = $1; print }'); fi
  fi
  echo "${2:-$st}" >"$M/.git/main-sync.lock/start"
}
# holdlock SECONDS: hold main-sync's flock from a background perl for SECONDS; returns once it is
# held, with the holder's PID in $holder.
holdlock() {
  perl -MFcntl=:flock -e 'open(my $f, ">>", $ARGV[0]) or die; flock($f, LOCK_EX) or die; open(my $r, ">", $ARGV[2]); close $r; sleep $ARGV[1]' \
    "$M/.git/main-sync.flock" "$1" "$BATS_TEST_TMPDIR/held" 3>&- &
  holder=$!
  for _ in $(seq 100); do [ -e "$BATS_TEST_TMPDIR/held" ] && break; sleep 0.05; done
  [ -e "$BATS_TEST_TMPDIR/held" ]
}
ms() { run "$SCRIPTS/main-sync.sh" --repo-dir "$M" "$@"; }

@test "a clean checkout behind origin is fast-forwarded" {
  land g one
  ms
  [ "$status" -eq 0 ]
  [[ "$output" == "main-sync: fast-forwarded main "* ]]
  [ "$(git -C "$M" rev-parse HEAD)" = "$(git -C "$O" rev-parse main)" ]
  [ -f "$M/g" ]
  ms   # again: nothing to do
  [ "$status" -eq 0 ]; [[ "$output" == *"already up to date"* ]]
  [ -f "$M/.git/main-sync.flock" ]   # the lock file stays; the kernel lock went with the process
}

@test "tracked changes: skipped with a reason, HEAD unchanged, the edit kept" {
  land g one
  before=$(git -C "$M" rev-parse HEAD)
  echo edit >>"$M/f"
  ms
  [ "$status" -eq 0 ]
  [[ "$output" == "main-sync: skipped, $M has uncommitted changes to tracked files" ]]
  [ "$(git -C "$M" rev-parse HEAD)" = "$before" ]
  [ "$(tail -n 1 "$M/f")" = edit ]
}

@test "another branch and a detached HEAD are skipped" {
  land g one
  git -C "$M" checkout -q -b topic
  before=$(git -C "$M" rev-parse HEAD)
  ms
  [ "$status" -eq 0 ]
  [[ "$output" == "main-sync: skipped, $M is on topic, not main" ]]
  git -C "$M" checkout -q --detach
  ms
  [ "$status" -eq 0 ]
  [[ "$output" == "main-sync: skipped, $M has a detached HEAD" ]]
  [ "$(git -C "$M" rev-parse HEAD)" = "$before" ]
}

@test "--branch and --remote pick what to follow; a diverged checkout fails with exit 3" {
  land g one
  printf 'local\n' >"$M/l"; git -C "$M" add l; git -C "$M" commit -qm local
  ms --remote origin --branch main
  [ "$status" -eq 3 ]
  [[ "$output" == "main-sync: cannot fast-forward main to origin/main: "* ]]
  ms --remote nope --branch main
  [ "$status" -eq 3 ]
  [[ "$output" == *"fetch of nope/main failed"* ]]
}

@test "untracked build dirs that block the fast-forward are moved aside and the retry succeeds" {
  land build/out.txt tracked-now
  land app/node_modules/pkg/x js
  mkdir -p "$M/build" "$M/app/node_modules/pkg"
  echo mine >"$M/build/out.txt"; echo mine >"$M/app/node_modules/pkg/x"
  export ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state"
  # build/ is tracked upstream from this commit on, untracked here: it blocks.
  ms
  [ "$status" -eq 0 ]
  [[ "$output" == *"fast-forwarded main"*"moved untracked "*"aside to $ORCHESTRATE_STATE_DIR/main-sync/"* ]]
  [ "$(cat "$M/build/out.txt")" = tracked-now ]
  aside=$(printf '%s\n' "$ORCHESTRATE_STATE_DIR"/main-sync/*)
  [ "$(cat "$aside/build/out.txt")" = mine ]
  [ "$(cat "$aside/app/node_modules/pkg/x")" = mine ]
}

@test "an untracked file that is not a known build dir is never moved" {
  land notes.txt upstream
  echo mine >"$M/notes.txt"
  ms
  [ "$status" -eq 3 ]
  [[ "$output" == "main-sync: not fast-forwarding main: local untracked or ignored files would be overwritten: notes.txt; nothing moved" ]]
  [ "$(cat "$M/notes.txt")" = mine ]
}

@test "a second concurrent call waits on the lock and proceeds once it is free" {
  land g one
  holdlock 1
  ms --wait 20
  wait "$holder"
  [ "$status" -eq 0 ]
  [[ "$output" == "main-sync: fast-forwarded main "* ]]
}

@test "a lock that stays held times out with a reason (exit 4) and syncs nothing" {
  land g one
  before=$(git -C "$M" rev-parse HEAD)
  holdlock 30
  ms --wait 1
  kill "$holder"; wait "$holder" || true
  [ "$status" -eq 4 ]
  [[ "$output" == "main-sync: another main-sync holds the lock (waited 1s); not synced" ]]
  [ "$(git -C "$M" rev-parse HEAD)" = "$before" ]
}

@test "usage: -h prints the header, a missing --repo-dir is exit 2" {
  run "$SCRIPTS/main-sync.sh" -h
  [ "$status" -eq 0 ]; [[ "$output" == *"Usage: main-sync.sh --repo-dir DIR"* ]]
  run "$SCRIPTS/main-sync.sh"
  [ "$status" -eq 2 ]
  run "$SCRIPTS/main-sync.sh" --repo-dir "$BATS_TEST_TMPDIR"
  [ "$status" -eq 2 ]
}

@test "three waiters: exactly one holds the lock at a time (20 rounds, each holder sleeps inside)" {
  mkdir -p "$BATS_TEST_TMPDIR/gbin"
  cat >"$BATS_TEST_TMPDIR/gbin/git" <<'SH'
#!/bin/sh
case " $* " in *" fetch "*) echo "S" >>"$BATS_TEST_TMPDIR/seq"; sleep 0.2; echo "E" >>"$BATS_TEST_TMPDIR/seq" ;; esac
exec "$REAL_GIT" "$@"
SH
  chmod +x "$BATS_TEST_TMPDIR/gbin/git"
  # A short fetch timeout: orch_timeout's watchdog sleep outlives the script and holds bats' output
  # open until it ends, so the default 60 s would be most of this test's time.
  export REAL_GIT=$(command -v git) PATH="$BATS_TEST_TMPDIR/gbin:$PATH" ORCHESTRATE_FETCH_TIMEOUT=10
  for round in $(seq 20); do
    : >"$BATS_TEST_TMPDIR/seq"
    for n in 1 2 3; do "$SCRIPTS/main-sync.sh" --repo-dir "$M" --wait 60 >"$BATS_TEST_TMPDIR/out$n" 2>&1 & done
    wait
    q=$(tr -d '\n' <"$BATS_TEST_TMPDIR/seq")
    [ "$q" = SESESE ] || { echo "round $round: seq $q"; tail -n 3 "$BATS_TEST_TMPDIR"/out*; false; }
    [ -f "$M/.git/main-sync.flock" ]
  done
}

@test "a SIGKILLed holder's lock is free at once" {
  mkdir -p "$BATS_TEST_TMPDIR/gbin"
  cat >"$BATS_TEST_TMPDIR/gbin/git" <<'SH'
#!/bin/sh
case " $* " in *" fetch "*) if mkdir "$BATS_TEST_TMPDIR/once" 2>/dev/null; then echo $$ >"$BATS_TEST_TMPDIR/fetching"; exec sleep 30; fi ;; esac
exec "$REAL_GIT" "$@"
SH
  chmod +x "$BATS_TEST_TMPDIR/gbin/git"
  export REAL_GIT=$(command -v git) PATH="$BATS_TEST_TMPDIR/gbin:$PATH" ORCHESTRATE_FETCH_TIMEOUT=10
  "$SCRIPTS/main-sync.sh" --repo-dir "$M" >"$BATS_TEST_TMPDIR/out" 2>&1 3>&- &
  p=$!
  for _ in $(seq 100); do [ -s "$BATS_TEST_TMPDIR/fetching" ] && break; sleep 0.05; done
  [ -s "$BATS_TEST_TMPDIR/fetching" ]
  kill -9 "$p"; wait "$p" || true
  ms --wait 0
  kill "$(cat "$BATS_TEST_TMPDIR/fetching")" 2>/dev/null || true
  [ "$status" -eq 0 ]
  [[ "$output" == "main-sync: main already up to date with origin/main" ]]
}

@test "a child that outlives the holder (a backgrounded sleep) does not keep the lock" {
  mkdir -p "$BATS_TEST_TMPDIR/gbin"
  cat >"$BATS_TEST_TMPDIR/gbin/git" <<'SH'
#!/bin/sh
case " $* " in *" fetch "*) if mkdir "$BATS_TEST_TMPDIR/once" 2>/dev/null; then sleep 30 >/dev/null 2>&1 3>&- & echo $! >"$BATS_TEST_TMPDIR/orphan"; fi ;; esac
exec "$REAL_GIT" "$@"
SH
  chmod +x "$BATS_TEST_TMPDIR/gbin/git"
  export REAL_GIT=$(command -v git) PATH="$BATS_TEST_TMPDIR/gbin:$PATH" ORCHESTRATE_FETCH_TIMEOUT=10
  ms
  [ "$status" -eq 0 ]
  orphan=$(cat "$BATS_TEST_TMPDIR/orphan")
  kill -0 "$orphan"   # still running
  ms --wait 0
  kill "$orphan" 2>/dev/null || true
  [ "$status" -eq 0 ]
  [[ "$output" == "main-sync: main already up to date with origin/main" ]]
}

@test "an older main-sync's lock directory is waited on while its holder lives, whatever its age" {
  land g one
  mkold "$$"   # this live test process, with its own start time
  touch -t 200001010000 "$M/.git/main-sync.lock"
  ms --wait 1
  [ "$status" -eq 4 ]
  [[ "$output" == "main-sync: another main-sync holds the lock (waited 1s); not synced" ]]
  [ "$(cat "$M/.git/main-sync.lock/pid")" = "$$" ]
  rm -f "$M/.git/main-sync.lock/pid" "$M/.git/main-sync.lock/start"   # no pid file yet, and young
  ms --wait 1
  [ "$status" -eq 4 ]
  [ -d "$M/.git/main-sync.lock" ]
}

@test "an older main-sync's lock directory is removed when its holder is dead or its PID reused" {
  land g one
  sleep 0.1 & dead=$!; wait "$dead"
  mkold "$dead" 12345   # any start: the PID itself is gone
  ms --wait 5
  [ "$status" -eq 0 ]
  [[ "$output" == *"main-sync: removing $M/.git/main-sync.lock, an older main-sync's lock whose holder is gone"* ]]
  [[ "${lines[${#lines[@]}-1]}" == "main-sync: fast-forwarded main "* ]]
  [ ! -e "$M/.git/main-sync.lock" ]
  [ -f "$M/.git/main-sync.flock" ]
  land h two
  mkold "$$" "Thu Jan  1 00:00:00 2015"   # alive, but not the process that took it
  ms --wait 5
  [ "$status" -eq 0 ]
  [ ! -e "$M/.git/main-sync.lock" ]
  land i three
  mkdir "$M/.git/main-sync.lock"; touch -t 200001010000 "$M/.git/main-sync.lock"   # no pid, over 2 minutes
  ms --wait 5
  [ "$status" -eq 0 ]
  [ ! -e "$M/.git/main-sync.lock" ]
}

@test "an ignored local file the new commits would overwrite is never lost: exit 3, nothing moved" {
  echo '.env' >"$M/.gitignore"; git -C "$M" add .gitignore; git -C "$M" commit -qm ignore; git -C "$M" push -q origin HEAD:main
  git -C "$U" pull -q origin main
  echo 'SECRET=mine' >"$M/.env"
  printf 'x\n' >"$U/.env"; git -C "$U" add -f .env; git -C "$U" commit -qm env; git -C "$U" push -q origin HEAD:main
  before=$(git -C "$M" rev-parse HEAD)
  ms
  [ "$status" -eq 3 ]
  [[ "$output" == *"local untracked or ignored files would be overwritten: .env; nothing moved" ]]
  [ "$(cat "$M/.env")" = SECRET=mine ]
  [ "$(git -C "$M" rev-parse HEAD)" = "$before" ]
}

@test "other blockers fail the whole sync even when a build dir is among them; at most 5 paths are named" {
  land build/a one
  for n in 1 2 3 4 5 6 7; do land "x$n" "up$n"; done
  mkdir -p "$M/build"; echo mine >"$M/build/a"
  for n in 1 2 3 4 5 6 7; do echo mine >"$M/x$n"; done
  export ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state"
  ms
  [ "$status" -eq 3 ]
  [[ "$output" == *"(and 2 more); nothing moved" ]]
  [ "$(cat "$M/build/a")" = mine ]
  [ ! -e "$ORCHESTRATE_STATE_DIR/main-sync" ]
}

@test "nested build dirs (app/build and build) and a lookalike name are matched by whole path components" {
  land app/build/o one
  land build/o two
  land rebuild/o three
  mkdir -p "$M/app/build" "$M/build"; echo m1 >"$M/app/build/o"; echo m2 >"$M/build/o"
  export ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state"
  ms
  [ "$status" -eq 0 ]
  aside=$(printf '%s\n' "$ORCHESTRATE_STATE_DIR"/main-sync/*)
  [ "$(cat "$aside/app/build/o")" = m1 ]
  [ "$(cat "$aside/build/o")" = m2 ]
  [ "$(cat "$M/app/build/o")" = one ]
  [ "$(cat "$M/build/o")" = two ]
  [ ! -e "$aside/rebuild" ]
}

@test "a failing move is reported with exit 3 and nothing is merged" {
  land build/o one
  mkdir -p "$M/build"; echo mine >"$M/build/o"
  export ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state"
  mkdir -p "$ORCHESTRATE_STATE_DIR"; echo file >"$ORCHESTRATE_STATE_DIR/main-sync"   # the aside root cannot be made
  before=$(git -C "$M" rev-parse HEAD)
  ms
  [ "$status" -eq 3 ]
  [[ "$output" == "main-sync: could not move build aside to "* ]]
  [ "$(git -C "$M" rev-parse HEAD)" = "$before" ]
  [ "$(cat "$M/build/o")" = mine ]
}

@test "ssh never prompts (BatchMode unless GIT_SSH_COMMAND is set) and a stalled fetch times out" {
  land g one
  mkdir -p "$BATS_TEST_TMPDIR/gbin"
  cat >"$BATS_TEST_TMPDIR/gbin/git" <<'SH'
#!/bin/sh
case " $* " in *" fetch "*) echo "$GIT_SSH_COMMAND|$GIT_TERMINAL_PROMPT" >"$BATS_TEST_TMPDIR/probe"; [ -z "$STALL" ] || exec sleep 30; exit 0 ;; esac
exec "$REAL_GIT" "$@"
SH
  chmod +x "$BATS_TEST_TMPDIR/gbin/git"
  export REAL_GIT=$(command -v git) PATH="$BATS_TEST_TMPDIR/gbin:$PATH"
  ms
  [ "$(cat "$BATS_TEST_TMPDIR/probe")" = "ssh -o BatchMode=yes -o ConnectTimeout=20|0" ]
  GIT_SSH_COMMAND="ssh -i key" ms
  [ "$(cat "$BATS_TEST_TMPDIR/probe")" = "ssh -i key|0" ]
  STALL=1 ORCHESTRATE_FETCH_TIMEOUT=1 ms
  [ "$status" -eq 3 ]
  [[ "$output" == "main-sync: fetch of origin/main timed out after 1s" ]]
}

@test "names git would quote (non-ASCII, a double quote, a newline) are still found: nothing lost" {
  printf '*.sec\n' >"$M/.gitignore"; git -C "$M" add .gitignore; git -C "$M" commit -qm ig; git -C "$M" push -q origin HEAD:main
  git -C "$U" pull -q origin main
  n1="données.sec"; n2='q"x.sec'; n3=$'new\nline.sec'
  for n in "$n1" "$n2" "$n3"; do echo mine >"$M/$n"; echo up >"$U/$n"; git -C "$U" add -f -- "$n"; done
  git -C "$U" commit -qm names; git -C "$U" push -q origin HEAD:main
  before=$(git -C "$M" rev-parse HEAD)
  ms
  [ "$status" -eq 3 ]
  [[ "$output" == *"données.sec"* && "$output" == *'q\"x.sec'* && "$output" == *"new"*"line.sec"* ]]
  [[ "$output" == *"nothing moved" ]]
  for n in "$n1" "$n2" "$n3"; do [ "$(cat "$M/$n")" = mine ]; done
  [ "$(git -C "$M" rev-parse HEAD)" = "$before" ]
}

@test "an ignored local dir replaced upstream by a file, and a local file under an upstream dir, are refused" {
  printf 'cache/\nflat\n' >"$M/.gitignore"; git -C "$M" add .gitignore; git -C "$M" commit -qm ig; git -C "$M" push -q origin HEAD:main
  git -C "$U" pull -q origin main
  mkdir -p "$M/cache"; echo mine >"$M/cache/keep"
  echo up >"$U/cache"; git -C "$U" add -f cache; git -C "$U" commit -qm dir-to-file; git -C "$U" push -q origin HEAD:main
  ms
  [ "$status" -eq 3 ]
  [[ "$output" == *"overwritten: cache;"* ]]
  [ "$(cat "$M/cache/keep")" = mine ]
  # file -> dir: upstream adds flat/x while flat is a local ignored file
  echo mine >"$M/flat"
  git -C "$U" rm -q cache; mkdir -p "$U/flat"; echo up >"$U/flat/x"; git -C "$U" add -f flat/x; git -C "$U" commit -qm file-to-dir; git -C "$U" push -q origin HEAD:main
  ms
  [ "$status" -eq 3 ]
  [[ "$output" == *"overwritten: "*"flat"* ]]
  [ "$(cat "$M/flat")" = mine ]
}

@test "a 3000-file diff is checked in one pass and finishes in seconds" {
  mkdir "$M/d"; mkdir "$U/d"
  for n in $(seq 1 3000); do echo a >"$U/d/f$n"; done
  git -C "$U" add -A; git -C "$U" commit -qm many; git -C "$U" push -q origin HEAD:main
  git -C "$M" pull -q --ff-only origin main
  for n in $(seq 1 3000); do echo b >"$U/d/f$n"; done
  git -C "$U" commit -qam many2; git -C "$U" push -q origin HEAD:main
  echo local >"$M/untracked-file"
  start=$SECONDS
  ms
  [ "$status" -eq 0 ]
  [[ "$output" == "main-sync: fast-forwarded main "* ]]
  [ $((SECONDS - start)) -lt 10 ]
}

@test "orch_timeout stops a command and its sleeping grandchild promptly, with exit 124" {
  start=$SECONDS
  run bash -c 'source "$1/_lib.sh"; out=$(orch_timeout 1 bash -c "sleep 20 & wait"); echo "rc=$? [$out]"' _ "$SCRIPTS"
  [ "$output" = "rc=124 []" ]
  [ $((SECONDS - start)) -lt 8 ]
  run bash -c 'source "$1/_lib.sh"; orch_timeout 5 bash -c "exit 7"' _ "$SCRIPTS"
  [ "$status" -eq 7 ]
}
