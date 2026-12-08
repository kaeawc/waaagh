#!/usr/bin/env bats
# Shared builds per commit (#215): verification and device lanes on one tree fingerprint build once
# (shared-build.sh); the first lane builds under a lock and marks the build complete, the others
# reuse it read-only or as a copy, a failed build leaves no marker, and old shared builds are pruned
# to a cap (also through wt-cleanup.sh's build rows). The build lock (#523) is a flock on <key>.flock
# and the <key>.lock directory under it: only the flock holder breaks a dead holder's lock, a live
# holder's is never broken, and the build runs without the flock's fd. The build tool is a stub that
# counts its runs; waits run on a fake clock.
# Run: bats shared-build.bats

setup() {
  load test_helper
  stub_spectra   # wt-cleanup and shared-build ask spectra who works in a tree (#331)
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  T=$BATS_TEST_TMPDIR BIN="$BATS_TEST_TMPDIR/bin"
  export ORCHESTRATE_BUILD_ROOT="$T/build" ORCHESTRATE_STATE_DIR="$T/state" ORCHESTRATE_NOW=1000 \
    SHARED_BUILD_POLL=10 SHARED_BUILD_SLEEP=0.01 COUNT="$T/count"
  unset ORCHESTRATE_LANE_CLASS ORCHESTRATE_BUILD_SHARE ORCHESTRATE_LANE_ID ORCHESTRATE_SHARED_WAIT \
    ORCHESTRATE_SHARED_BUILD_KEEP ORCHESTRATE_SHARED_BUILD_MAX_MB ORCHESTRATE_SHARED_BUILD_MAX_AGE GO FAIL
  mkdir -p "$BIN"
  printf '%s\n' '#!/usr/bin/env bash' \
    'echo run >>"$COUNT"' \
    'if [[ -n "${GO:-}" ]]; then echo $$ >"$GO.started"; for _ in $(seq 1 200); do [[ -e "$GO" ]] && break; sleep 0.05; done; fi' \
    '[[ "${FAIL:-}" != 1 ]] || { mkdir -p out; echo half >out/app.apk; exit 3; }' \
    'mkdir -p out/sub; echo "apk $(git rev-parse HEAD)" >out/app.apk; echo lib >out/sub/lib.so' \
    'if [[ -n "${ORCHESTRATE_SHARED_BUILD_OUT:-}" ]]; then echo direct >"$ORCHESTRATE_SHARED_BUILD_OUT/direct.txt"; fi' \
    'echo built' >"$BIN/mkapk"
  chmod +x "$BIN/mkapk"
  # sed and perl pass through to the real ones, with two test hooks: SED_LIE (a file) answers the
  # first `sed -n 1p .../owner` with its content, a pid read before the lock changed hands (#523);
  # PERL_GATE_PID makes the first non-blocking flock try wait (marking $T/gated) until that pid exits;
  # PERL_SWAP (a file) is renamed over the flock file just before the first one (marking $T/swapped):
  # the sweep removed the file the run opened, and another file is at the path (#533).
  printf '%s\n' '#!/usr/bin/env bash' \
    'if [[ -n "${SED_LIE:-}" && "$1 $2" == "-n 1p" && "${3:-}" == */owner ]] && mkdir "$SED_LIE.used" 2>/dev/null; then cat "$SED_LIE"; exit 0; fi' \
    "exec $(command -v sed) \"\$@\"" >"$BIN/sed"
  printf '%s\n' '#!/usr/bin/env bash' \
    'if [[ -n "${PERL_GATE_PID:-}" && "$*" == *LOCK_NB* ]] && mkdir "$T/gated" 2>/dev/null; then' \
    '  for _ in $(seq 1 200); do kill -0 "$PERL_GATE_PID" 2>/dev/null || break; sleep 0.05; done' \
    'fi' \
    'if [[ -n "${PERL_SWAP:-}" && "$*" == *LOCK_NB* ]] && mkdir "$T/swapped" 2>/dev/null; then mv "$PERL_SWAP" "${@: -1}"; fi' \
    "exec $(command -v perl) \"\$@\"" >"$BIN/perl"
  # PS_SWAP (a file): the first ps of pid 1 also overwrites the lock's owner with it, a change
  # between the judgement and the re-read (an older copy taking the lock).
  printf '%s\n' '#!/usr/bin/env bash' \
    'if [[ -n "${PS_SWAP:-}" && "${@: -1}" == 1 ]] && mkdir "$PS_SWAP.used" 2>/dev/null; then cat "$PS_SWAP" >"$PS_LOCK/owner"; fi' \
    "exec $(command -v ps) \"\$@\"" >"$BIN/ps"
  chmod +x "$BIN/sed" "$BIN/perl" "$BIN/ps"
  export PATH="$BIN:$PATH" T
  S="$T/src"
  git init -q "$S"
  printf 'out/\n' >"$S/.gitignore"
  echo one >"$S/f"
  git -C "$S" add -A
  git -C "$S" commit -qm one
  git -C "$S" worktree add -q --detach "$T/a"
  git -C "$S" worktree add -q --detach "$T/b"
}

teardown() {
  if [[ -n "${hold_pid:-}" ]]; then kill "$hold_pid" 2>/dev/null || true; fi
  touch "$T/unflock" "$T/go"
  if [[ -n "${flock_pid:-}" ]]; then kill "$flock_pid" 2>/dev/null || true; fi
  chmod -R u+w "$T/build" 2>/dev/null || true
}

sb() { "$SCRIPTS/shared-build.sh" "$@"; }
runs() { if [[ -f "$COUNT" ]]; then wc -l <"$COUNT" | tr -d ' '; else echo 0; fi; }
row() { printf '%s\n' "$output" | awk -F'\t' '$1 == "shared-build"' | tail -n 1; }
fp() { "$SCRIPTS/fingerprint.sh" --dir "$1" --fingerprint-only; }
# shared: the shared root's entries but the per-key flock files.
shared() { ls -A "$T/build/shared" | grep -v '\.flock$' || true; }
# wait_for PATH: up to 10 s for PATH to exist.
wait_for() {
  local i
  for ((i = 0; i < 200; i++)); do [ -e "$1" ] && return 0; sleep 0.05; done
  echo "timed out waiting for $1" >&2
  return 1
}
lstart() { ps -o lstart= -p "$1" | sed 's/^ *//; s/ *$//; s/  */ /g'; }
# hold_flock FILE: a live process (flock_pid) that holds the flock on FILE until $T/unflock exists:
# another lane that holds it while it judges a lock or builds.
hold_flock() {
  perl -MFcntl=:flock -e 'open(my $f, ">>", $ARGV[0]) or die; flock($f, LOCK_EX) or die;
    open(my $m, ">", $ARGV[1]) or die; close $m;
    for (1 .. 600) { last if -e $ARGV[2]; select(undef, undef, undef, 0.05) }' "$1" "$T/flocked" "$T/unflock" 3>&- &
  flock_pid=$!
  wait_for "$T/flocked"
}
# age_min PATH MINUTES: set PATH's mtime MINUTES minutes in the past.
age_min() { perl -e '$t = time - 60 * $ARGV[1]; utime($t, $t, $ARGV[0]) or exit 1' "$1" "$2"; }

@test "two verify lanes on one commit build once; the second reuses the read-only artifacts" {
  run sb --class verify --name apk --dir "$T/a" --artifact out/app.apk --artifact out/sub -- mkapk
  [ "$status" -eq 0 ]
  [[ "$output" == *built* ]]
  D="$T/build/shared/$(fp "$T/a")--apk"
  [ "$(row)" = "$(printf 'shared-build\tbuilt\t%s' "$D")" ]
  [ "$(cat "$D/out/app.apk")" = "apk $(git -C "$S" rev-parse HEAD)" ]
  [ "$(cat "$D/out/sub/lib.so")" = lib ]
  [ "$(cat "$D/direct.txt")" = direct ]
  [[ "$(cat "$D/.done")" == *$'fingerprint\t'"$(fp "$T/a")"* ]]
  [[ "$(cat "$D/.done")" == *$'lane\ta'* ]]
  [ -z "$(find "$D" -mindepth 1 -perm -u=w ! -name .used)" ]
  [ "$(runs)" = 1 ]
  # Lane b, same commit, another worktree: no build, the same directory.
  ORCHESTRATE_NOW=1500 ORCHESTRATE_LANE_CLASS=device run sb --name apk --dir "$T/b" --artifact out/app.apk -- mkapk
  [ "$status" -eq 0 ]
  [ "$(row)" = "$(printf 'shared-build\treused\t%s' "$D")" ]
  [ "$(runs)" = 1 ]
  [ ! -e "$T/b/out" ]
  [ "$(cat "$D/.used")" = 1500 ]
  # --copy: a writable copy without the markers.
  run sb --class device --name apk --dir "$T/b" --copy "$T/b/prebuilt" -- mkapk
  [ "$(row)" = "$(printf 'shared-build\treused\t%s' "$(cd "$T/b/prebuilt" && pwd -P)")" ]
  [ "$(cat "$T/b/prebuilt/out/app.apk")" = "apk $(git -C "$S" rev-parse HEAD)" ]
  [ ! -e "$T/b/prebuilt/.done" ]
  [ -z "$(find "$T/b/prebuilt" ! -perm -u=w)" ]
  [ "$(runs)" = 1 ]
}

@test "another commit, another name, or a dirty tree is another build" {
  run sb --class verify --name apk --dir "$T/a" -- mkapk
  [ "$(runs)" = 1 ]
  run sb --class verify --name ios-runner --dir "$T/b" -- mkapk
  [[ "$(row)" == *$'\tbuilt\t'*--ios-runner ]]
  [ "$(runs)" = 2 ]
  echo two >"$T/b/f"
  run sb --class verify --name apk --dir "$T/b" -- mkapk
  [[ "$(row)" == *$'\tbuilt\t'* ]]
  [ "$(runs)" = 3 ]
  git -C "$T/b" commit -qam two
  run sb --class verify --name apk --dir "$T/b" -- mkapk
  [[ "$(row)" == *$'\tbuilt\t'* ]]
  [ "$(runs)" = 4 ]
  # Without --name the key is a hash of the command and artifacts: the same command shares.
  run sb --class verify --dir "$T/a" -- mkapk
  [[ "$(row)" == *$'\tbuilt\t'* ]]
  run sb --class verify --dir "$T/a" -- mkapk
  [[ "$(row)" == *$'\treused\t'* ]]
  [ "$(runs)" = 5 ]
}

@test "implementation lanes and ORCHESTRATE_BUILD_SHARE=off build privately, every time" {
  run sb --name apk --dir "$T/a" --artifact out/app.apk -- mkapk
  [ "$status" -eq 0 ]
  P=$(row | cut -f3)
  [[ "$(row)" == $'shared-build\tprivate\t'"$T/build/a-"*/artifacts/apk ]]
  [ "$(cat "$P/out/app.apk")" = "apk $(git -C "$S" rev-parse HEAD)" ]
  [ "$(cat "$P/direct.txt")" = direct ]
  run sb --name apk --dir "$T/a" --artifact out/app.apk -- mkapk
  [ "$(runs)" = 2 ]
  ORCHESTRATE_BUILD_SHARE=off run sb --class verify --name apk --dir "$T/b" -- mkapk
  [[ "$(row)" == *$'\tprivate\t'* ]]
  ORCHESTRATE_BUILD_SHARE="impl,device" run sb --class impl --name apk --dir "$T/b" -- mkapk
  [[ "$(row)" == *$'\tbuilt\t'* ]]
  [ "$(runs)" = 4 ]
  [ -d "$T/build/shared/$(fp "$T/a")--apk" ]
  # Not a checkout: no fingerprint, so a verify lane builds privately and says so.
  mkdir "$T/plain"
  run --separate-stderr sb --class verify --name apk --dir "$T/plain" -- true
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"no tree fingerprint"* ]]
  [[ "$output" == *$'\tprivate\t'* ]]
  # A failing private build passes its exit code through.
  FAIL=1 run sb --name apk --dir "$T/a" -- mkapk
  [ "$status" -eq 3 ]
}

@test "a failed or partial build leaves no marker, and the next lane rebuilds" {
  FAIL=1 run --separate-stderr sb --class verify --name apk --dir "$T/a" --artifact out/app.apk -- mkapk
  [ "$status" -eq 3 ]
  [[ "$stderr" == *"no completion marker, the next lane rebuilds"* ]]
  [ -z "$(shared)" ]
  # CMD succeeds but an artifact is missing: exit 1, still no marker.
  run --separate-stderr sb --class verify --name apk --dir "$T/b" --artifact out/missing.apk -- mkapk
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"--artifact out/missing.apk is missing"* ]]
  [ -z "$(shared)" ]
  run sb --class verify --name apk --dir "$T/b" --status
  [ "$status" -eq 1 ]
  [[ "$output" == $'shared-build\tmissing\t'* ]]
  run sb --class verify --name apk --dir "$T/b" --artifact out/app.apk -- mkapk
  [ "$status" -eq 0 ]
  [[ "$(row)" == *$'\tbuilt\t'* ]]
  [ "$(runs)" = 3 ]
  run sb --class verify --name apk --dir "$T/a" --status
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'shared-build\tready\t%s' "$T/build/shared/$(fp "$T/a")--apk")" ]
  run sb --name apk --dir "$T/a" --status
  [ "$status" -eq 1 ]
  [[ "$output" == $'shared-build\tprivate\t'* ]]
  # A finished-looking dir with no marker (left by hand) is rebuilt over.
  D="$T/build/shared/$(fp "$T/a")--other"
  mkdir -p "$D"; echo stale >"$D/junk"; chmod a-w "$D/junk"
  run sb --class verify --name other --dir "$T/a" -- mkapk
  [[ "$(row)" == *$'\tbuilt\t'* ]]
  [ ! -e "$D/junk" ]
}

@test "a lane waits for another lane's build of the same commit and then reuses it" {
  export GO="$T/go"
  sb --class verify --name apk --dir "$T/a" --artifact out/app.apk -- mkapk >"$T/a.out" 2>&1 &
  a_pid=$!
  for _ in $(seq 1 200); do [[ -e "$GO.started" ]] && break; sleep 0.05; done
  [ -e "$GO.started" ]
  unset GO
  SHARED_BUILD_POLL=1 SHARED_BUILD_SLEEP=0.05 sb --class verify --name apk --dir "$T/b" -- mkapk >"$T/b.out" 2>"$T/b.err" &
  b_pid=$!
  for _ in $(seq 1 200); do [[ -s "$T/b.err" ]] && break; sleep 0.05; done
  [[ "$(cat "$T/b.err")" == *"waiting for a to finish building"* ]]
  touch "$T/go"
  wait "$a_pid"
  wait "$b_pid"
  [[ "$(cat "$T/a.out")" == *$'\tbuilt\t'* ]]
  [[ "$(cat "$T/b.out")" == *$'\treused\t'* ]]
  [ "$(runs)" = 1 ]
}

@test "the wait is bounded on the fake clock; a live holder is never broken, however long; a dead one is" {
  F=$(fp "$T/a")
  mkdir -p "$T/build/shared/$F--apk.lock"
  sleep 300 & hold_pid=$!
  printf '%s\n1000\nlane-x\n' "$hold_pid" >"$T/build/shared/$F--apk.lock/owner"
  run --separate-stderr sb --class verify --name apk --dir "$T/a" --wait 30 -- mkapk
  [ "$status" -eq 75 ]
  [[ "$stderr" == *"still being built by lane-x after 30s"* ]]
  [ "$(runs)" = 0 ]
  # The same live holder hours later on the fake clock (an older copy's lock, line 2 its epoch):
  # still not broken (#523).
  ORCHESTRATE_NOW=90000 run --separate-stderr sb --class verify --name apk --dir "$T/a" --wait 0 -- mkapk
  [ "$status" -eq 75 ]
  [ "$(printf '%s\n' "$stderr" | grep -c "breaking the stale build lock" || true)" -eq 0 ]
  [ "$(runs)" = 0 ]
  [ "$(sed -n 1p "$T/build/shared/$F--apk.lock/owner")" = "$hold_pid" ]
  # A holder whose PID is gone: broken at once.
  sleep 0 & dead=$!
  wait "$dead"
  mkdir -p "$T/build/shared/$F--two.lock"
  printf '%s\n1000\nlane-y\n' "$dead" >"$T/build/shared/$F--two.lock/owner"
  run sb --class verify --name two --dir "$T/a" --wait 0 -- mkapk
  [ "$status" -eq 0 ]
  [[ "$(row)" == *$'\tbuilt\t'* ]]
  # A held lock does not hold up a lane whose build is already complete.
  mkdir -p "$T/build/shared/$F--two.lock"
  printf '%s\n1000\nlane-z\n' "$hold_pid" >"$T/build/shared/$F--two.lock/owner"
  run sb --class verify --name two --dir "$T/b" --wait 0 -- mkapk
  [[ "$(row)" == *$'\treused\t'* ]]
  [ "$(runs)" = 1 ]
}

@test "a dead holder's lock is broken, but only by the lane that holds the flock (#523)" {
  F=$(fp "$T/a") L="$T/build/shared/$(fp "$T/a")--apk.lock"
  sleep 0 & dead=$!
  wait "$dead"
  mkdir -p "$L"
  printf '%s\n%s\nlane-x\n' "$dead" "Thu Jan 1 00:00:00 2026" >"$L/owner"
  # Another lane holds the flock (it is judging this lock, or has broken it and builds): hands off.
  hold_flock "$T/build/shared/$F--apk.flock"
  run --separate-stderr sb --class verify --name apk --dir "$T/a" --wait 0 -- mkapk
  [ "$status" -eq 75 ]
  [[ "$stderr" == *"still being built by lane-x"* ]]
  [ "$(runs)" = 0 ]
  [ "$(sed -n 1p "$L/owner")" = "$dead" ]
  touch "$T/unflock"
  wait "$flock_pid"
  # The flock is free: this lane judges the lock, breaks it and builds.
  run --separate-stderr sb --class verify --name apk --dir "$T/a" --wait 0 -- mkapk
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"breaking the stale build lock of $F--apk (holder $dead)"* ]]
  [[ "$(row)" == *$'\tbuilt\t'* ]]
  [ "$(runs)" = 1 ]
  [ ! -e "$L" ]
}

@test "a lock whose pid is alive with another start time (a reused pid) is broken (#523)" {
  F=$(fp "$T/a") L="$T/build/shared/$(fp "$T/a")--apk.lock"
  mkdir -p "$L"
  printf '%s\n%s\nlane-x\n' "$$" "Thu Jan 1 00:00:00 2026" >"$L/owner"
  run --separate-stderr sb --class verify --name apk --dir "$T/a" --wait 0 -- mkapk
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"breaking the stale build lock of $F--apk (holder $$)"* ]]
  [[ "$(row)" == *$'\tbuilt\t'* ]]
  [ "$(runs)" = 1 ]
  [ ! -e "$L" ]
}

@test "a pid-less lock is broken once over a minute old, and only by the flock holder (#523)" {
  F=$(fp "$T/a") L="$T/build/shared/$(fp "$T/a")--apk.lock"
  # A run killed between its mkdir and its owner write: young, it is still held.
  mkdir -p "$L"
  run sb --class verify --name apk --dir "$T/a" --wait 0 -- mkapk
  [ "$status" -eq 75 ]
  [ -d "$L" ]
  age_min "$L" 2
  hold_flock "$T/build/shared/$F--apk.flock"
  run sb --class verify --name apk --dir "$T/a" --wait 0 -- mkapk
  [ "$status" -eq 75 ]
  [ -d "$L" ]
  [ "$(runs)" = 0 ]
  touch "$T/unflock"
  wait "$flock_pid"
  run --separate-stderr sb --class verify --name apk --dir "$T/a" --wait 0 -- mkapk
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"breaking the stale build lock of $F--apk (holder unknown)"* ]]
  [[ "$(row)" == *$'\tbuilt\t'* ]]
  [ ! -e "$L" ]
}

@test "a lock is left alone when it changes before the removal, holds other files, or the flock file cannot be opened (#523)" {
  F=$(fp "$T/a") L="$T/build/shared/$(fp "$T/a")--apk.lock"
  mkdir -p "$L"
  # Judged dead (pid 1 runs with another start time; kill -0 may be refused, ps still sees it), but
  # an older copy's owner lands before the re-read: not removed.
  printf '1\n%s\nlane-x\n' "Thu Jan 1 00:00:00 2026" >"$L/owner"
  printf '%s\n1000\nlane-old\n' "$$" >"$T/swap"
  PS_SWAP="$T/swap" PS_LOCK="$L" run --separate-stderr sb --class verify --name apk --dir "$T/a" --wait 0 -- mkapk
  [ "$status" -eq 75 ]
  [[ "$stderr" == *"still being built by lane-old"* ]]
  [ "$(sed -n 1p "$L/owner")" = "$$" ]
  # Pid 1 with another start time and nothing else changing: broken.
  printf '1\n%s\nlane-x\n' "Thu Jan 1 00:00:00 2026" >"$L/owner"
  run --separate-stderr sb --class verify --name apk --dir "$T/a" --wait 0 -- mkapk
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"breaking the stale build lock of $F--apk (holder 1)"* ]]
  # A dead holder's lock with something else in it is left in place.
  sleep 0 & dead=$!
  wait "$dead"
  L2="$T/build/shared/$F--two.lock"
  mkdir -p "$L2"
  printf '%s\n%s\nlane-y\n' "$dead" "Thu Jan 1 00:00:00 2026" >"$L2/owner"
  touch "$L2/other"
  run sb --class verify --name two --dir "$T/a" --wait 0 -- mkapk
  [ "$status" -eq 75 ]
  [ -f "$L2/other" ]
  [ "$(runs)" = 1 ]
  # The flock file cannot be opened: exit 1, nothing built.
  mkdir "$T/build/shared/$F--three.flock"
  run --separate-stderr sb --class verify --name three --dir "$T/a" -- mkapk
  [ "$status" -eq 1 ]
  [ "$stderr" = "shared-build.sh: cannot open $T/build/shared/$F--three.flock" ]
  [ "$(runs)" = 1 ]
}

@test "a live third lane's lock is never removed, even when the waiter read an earlier holder's pid (#523)" {
  F=$(fp "$T/a") L="$T/build/shared/$(fp "$T/a")--apk.lock"
  # P3 holds the flock and the lock; the waiter's read of the owner returns P1, a holder that has
  # since released and exited (race B: the read, then the change of hands, then the verdict).
  mkdir -p "$L"
  hold_flock "$T/build/shared/$F--apk.flock"
  printf '%s\n%s\nlane-3\n' "$flock_pid" "$(lstart "$flock_pid")" >"$L/owner"
  sleep 0 & p1=$!
  wait "$p1"
  echo "$p1" >"$T/p1"
  SED_LIE="$T/p1" run --separate-stderr sb --class verify --name apk --dir "$T/a" --wait 0 -- mkapk
  [ "$status" -eq 75 ]
  [[ "$stderr" == *"still being built by lane-3"* ]]
  [ "$(runs)" = 0 ]
  [ "$(sed -n 1p "$L/owner")" = "$flock_pid" ]
  [ "$(sed -n 3p "$L/owner")" = lane-3 ]
}

@test "a killed lane's build, still running, does not keep the lock from the next lane (#523)" {
  export GO="$T/go"
  F=$(fp "$T/a")
  # The script itself in the background (not the sb function), so $! is its pid.
  "$SCRIPTS/shared-build.sh" --class verify --name apk --dir "$T/a" -- mkapk >/dev/null 2>&1 3>&- &
  a=$!
  wait_for "$GO.started"
  build=$(cat "$GO.started")
  kill -9 "$a"
  wait "$a" || true
  # Its build is an orphan that still runs (it waits for $GO); the flock must be free all the same.
  kill -0 "$build"
  unset GO
  run --separate-stderr sb --class verify --name apk --dir "$T/b" --wait 5 -- mkapk
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"breaking the stale build lock of $F--apk (holder $a)"* ]]
  [[ "$(row)" == *$'\tbuilt\t'* ]]
  [ "$(runs)" = 2 ]
  [ ! -e "$T/build/shared/$F--apk.lock" ]
  kill -0 "$build"
  touch "$T/go"
  for _ in $(seq 1 200); do kill -0 "$build" 2>/dev/null || break; sleep 0.05; done
}

# tombs KEY: how many tombstones (<key>.lock.dead.*) of KEY are left. paused: wait (10 s at most)
# for the run paused by ORCHESTRATE_SHARED_BUILD_TEST_PAUSE=$T/p between its rename and removal.
tombs() { find "$T/build/shared" -maxdepth 1 -name "$1.lock.dead.*" | wc -l | tr -d ' '; }
paused() { wait_for "$T/p/buried"; }

@test "a run killed between the rename and the removal of its release, or of a break, blocks nobody (#538)" {
  F=$(fp "$T/a") R="$T/build/shared"
  mkdir "$T/p"
  # Killed mid-release (the EXIT trap's, after a failed build): the lock is gone, its tombstone left.
  FAIL=1 ORCHESTRATE_SHARED_BUILD_TEST_PAUSE="$T/p" "$SCRIPTS/shared-build.sh" --class verify --name apk --dir "$T/a" -- mkapk >/dev/null 2>&1 3>&- &
  a=$!
  paused
  kill -9 "$a"
  wait "$a" || true
  [ ! -e "$R/$F--apk.lock" ]
  [ "$(tombs "$F--apk")" -eq 1 ]
  # The next run takes the lock at once (--wait 0, no minute's wait on a pid-less lock), sweeps
  # the tombstone and builds.
  run --separate-stderr sb --class verify --name apk --dir "$T/a" --wait 0 -- mkapk
  [ "$status" -eq 0 ]
  [[ "$(row)" == *$'\tbuilt\t'* ]]
  [[ "$stderr" != *breaking* ]]
  [ "$(tombs "$F--apk")" -eq 0 ]
  [ ! -e "$R/$F--apk.lock" ]
  # Killed mid-break of a dead holder's lock: the same.
  rm -f "$T/p/buried"
  sleep 0 & dead=$!
  wait "$dead"
  mkdir -p "$R/$F--two.lock"
  printf '%s\n%s\nlane-x\n' "$dead" "Thu Jan 1 00:00:00 2026" >"$R/$F--two.lock/owner"
  ORCHESTRATE_SHARED_BUILD_TEST_PAUSE="$T/p" "$SCRIPTS/shared-build.sh" --class verify --name two --dir "$T/a" -- mkapk >/dev/null 2>&1 3>&- &
  a=$!
  paused
  kill -9 "$a"
  wait "$a" || true
  [ ! -e "$R/$F--two.lock" ]
  [ "$(tombs "$F--two")" -eq 1 ]
  run --separate-stderr sb --class verify --name two --dir "$T/a" --wait 0 -- mkapk
  [ "$status" -eq 0 ]
  [[ "$(row)" == *$'\tbuilt\t'* ]]
  [[ "$stderr" != *breaking* ]]
  [ "$(tombs "$F--two")" -eq 0 ]
  [ "$(runs)" = 3 ]
}

@test "a live run mid-release keeps its tombstone and the lock; the sweep leaves a live holder's lock (#538)" {
  F=$(fp "$T/a") R="$T/build/shared"
  mkdir "$T/p"
  FAIL=1 ORCHESTRATE_SHARED_BUILD_TEST_PAUSE="$T/p" "$SCRIPTS/shared-build.sh" --class verify --name apk --dir "$T/a" -- mkapk >/dev/null 2>&1 3>&- &
  a=$!
  paused
  # It holds the flock while it buries: the next run waits (exit 75) and sweeps nothing; the prune
  # neither takes the tombstone for a build nor removes it or the flock file.
  run sb --class verify --name apk --dir "$T/a" --wait 0 -- mkapk
  [ "$status" -eq 75 ]
  [ "$(tombs "$F--apk")" -eq 1 ]
  run "$SCRIPTS/wt-cleanup.sh" --repo-dir "$S" --apply
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | grep -c -e '\.lock\.dead\.' -e "--apk.flock" || true)" -eq 0 ]
  [ "$(tombs "$F--apk")" -eq 1 ]
  [ -f "$R/$F--apk.flock" ]
  touch "$T/p/go"
  rc=0
  wait "$a" || rc=$?
  [ "$rc" -eq 3 ]
  [ "$(tombs "$F--apk")" -eq 0 ]
  [ ! -e "$R/$F--apk.lock" ]
  [ "$(runs)" = 1 ]
  # A dead run's tombstone beside a live holder's lock: the next run sweeps the tombstone, and
  # waits on the lock.
  mkdir -p "$R/$F--apk.lock" "$R/$F--apk.lock.dead.1.2"
  sleep 300 & hold_pid=$!
  printf '%s\n%s\nlane-x\n' "$hold_pid" "$(lstart "$hold_pid")" >"$R/$F--apk.lock/owner"
  run sb --class verify --name apk --dir "$T/a" --wait 0 -- mkapk
  [ "$status" -eq 75 ]
  [ "$(tombs "$F--apk")" -eq 0 ]
  [ "$(sed -n 1p "$R/$F--apk.lock/owner")" = "$hold_pid" ]
  [ "$(runs)" = 1 ]
}

@test "pin: a lane that takes the lock after the build it waited on finished reuses it (#523)" {
  export GO="$T/go"
  F=$(fp "$T/a")
  "$SCRIPTS/shared-build.sh" --class verify --name apk --dir "$T/a" -- mkapk >"$T/a.out" 2>&1 3>&- &
  a=$!
  wait_for "$GO.started"
  unset GO
  # Lane b finds no build yet, and its first flock try waits for lane a to exit (marking $T/gated):
  # it takes the lock after the build is complete, and the re-check under the lock reuses it.
  PERL_GATE_PID=$a "$SCRIPTS/shared-build.sh" --class verify --name apk --dir "$T/b" -- mkapk >"$T/b.out" 2>"$T/b.err" 3>&- &
  b=$!
  wait_for "$T/gated"
  touch "$T/go"
  wait "$a"
  wait "$b"
  [[ "$(cat "$T/a.out")" == *$'\tbuilt\t'* ]]
  [ "$(awk -F'\t' '$1 == "shared-build"' "$T/b.out")" = "$(printf 'shared-build\treused\t%s' "$T/build/shared/$F--apk")" ]
  [ ! -s "$T/b.err" ]
  [ "$(runs)" = 1 ]
  [ ! -e "$T/build/shared/$F--apk.lock" ]
}

@test "shared builds are pruned to the keep count and size cap; partial builds go too" {
  export ORCHESTRATE_SHARED_BUILD_KEEP=2
  for n in one two three; do
    ORCHESTRATE_NOW=$((1000 + ${#n})) run sb --class verify --name "$n" --dir "$T/a" -- mkapk
    [ "$status" -eq 0 ]
  done
  F=$(fp "$T/a") R="$T/build/shared"
  # one (1003), two (1003), three (1005): "two" sorts above "one" on a tie, so one goes.
  [ ! -e "$R/$F--one" ]
  [ -d "$R/$F--two" ]
  [ -d "$R/$F--three" ]
  # A staging dir of a dead builder, a marker-less dir, a live builder's staging dir and a lock.
  sleep 0 & dead=$!
  wait "$dead"
  sleep 300 & hold_pid=$!
  mkdir -p "$R/$F--x.tmp-$dead" "$R/$F--nomark" "$R/$F--y.tmp-$hold_pid" "$R/$F--z.lock"
  run "$SCRIPTS/wt-cleanup.sh" --repo-dir "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *$'build\t'"$R/$F--x.tmp-$dead"$'\tremovable: partial shared build, builder '"$dead is gone"* ]]
  [[ "$output" == *$'build\t'"$R/$F--nomark"$'\tremovable: shared build with no completion marker'* ]]
  [ "$(printf '%s\n' "$output" | grep -c -e "--y.tmp" -e "--z.lock" -e "--two" -e "--three" || true)" -eq 0 ]
  # A size cap of 0 MB keeps only the newest; a process inside a build keeps it.
  (cd "$R/$F--two" && exec sleep 300) & busy=$!
  ORCHESTRATE_SHARED_BUILD_MAX_MB=0 run "$SCRIPTS/wt-cleanup.sh" --repo-dir "$S" --apply
  kill "$busy"
  [[ "$output" == *$'build\t'"$R/$F--x.tmp-$dead"$'\tremoved: '* ]]
  [[ "$output" == *$'build\t'"$R/$F--nomark"$'\tremoved: '* ]]
  [[ "$output" == *$'build\t'"$R/$F--two"$'\tkeep: a process is working inside it'* ]]
  [ ! -e "$R/$F--x.tmp-$dead" ]
  [ ! -e "$R/$F--nomark" ]
  [ -d "$R/$F--two" ]
  [ -d "$R/$F--three" ]
  [ -d "$R/$F--y.tmp-$hold_pid" ]
  [ -d "$R/$F--z.lock" ]
  ORCHESTRATE_SHARED_BUILD_MAX_MB=0 run "$SCRIPTS/wt-cleanup.sh" --repo-dir "$S" --apply
  [[ "$output" == *$'build\t'"$R/$F--two"$'\tremoved: shared build over the cap (2 builds, 0 MB'* ]]
  [ ! -e "$R/$F--two" ]
  [ -d "$R/$F--three" ]
}

# ino PATH: PATH's device and inode.
ino() { perl -e '@s = stat($ARGV[0]) or exit 1; print "$s[0]:$s[1]\n"' "$1"; }

@test "the sweep drops a flock file only when its build and lock are gone and nobody holds it (#533)" {
  export ORCHESTRATE_SHARED_BUILD_KEEP=1
  F=$(fp "$T/a") R="$T/build/shared"
  run sb --class verify --name one --dir "$T/a" -- mkapk
  [ -f "$R/$F--one.flock" ]
  # Building two prunes one past the keep count; the same sweep drops one's flock file, keeps two's.
  run --separate-stderr sb --class verify --name two --dir "$T/a" -- mkapk
  [ "$status" -eq 0 ]
  [[ "$stderr" == *$'build\t'"$R/$F--one.flock"$'\tremoved: lock file of a shared build that is gone'* ]]
  [ ! -e "$R/$F--one" ]
  [ ! -e "$R/$F--one.flock" ]
  [ -f "$R/$F--two.flock" ]
  # A stale one with no build, one whose lock dir is there, and one whose flock is held.
  touch "$R/$F--stale.flock" "$R/$F--locked.flock" "$R/$F--held.flock"
  mkdir "$R/$F--locked.lock"
  hold_flock "$R/$F--held.flock"
  run "$SCRIPTS/wt-cleanup.sh" --repo-dir "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *$'build\t'"$R/$F--stale.flock"$'\tremovable: lock file of a shared build that is gone (dry run'* ]]
  [ "$(printf '%s\n' "$output" | grep -c -e "--two.flock" -e "--locked.flock" -e "--held.flock" || true)" -eq 0 ]
  [ -f "$R/$F--stale.flock" ]
  # The dry run took and dropped the stale file's flock: another process can take it.
  perl -MFcntl=:flock -e 'open(my $f, "<", $ARGV[0]) or exit 2; flock($f, LOCK_EX|LOCK_NB) or exit 1' "$R/$F--stale.flock"
  held=$(ino "$R/$F--held.flock")
  run "$SCRIPTS/wt-cleanup.sh" --repo-dir "$S" --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *$'build\t'"$R/$F--stale.flock"$'\tremoved: '* ]]
  [ ! -e "$R/$F--stale.flock" ]
  [ -f "$R/$F--two.flock" ]
  [ -f "$R/$F--locked.flock" ]
  [ "$(ino "$R/$F--held.flock")" = "$held" ]
  [ "$(printf '%s\n' "$output" | grep -c -e "--held.flock" -e "--locked.flock" || true)" -eq 0 ]
  # Released, the held one goes too; one that cannot be unlinked is kept and said so.
  touch "$T/unflock"
  wait "$flock_pid"
  chmod a-w "$R"
  run "$SCRIPTS/wt-cleanup.sh" --repo-dir "$S" --apply
  chmod u+w "$R"
  [[ "$output" == *$'build\t'"$R/$F--held.flock"$'\tkeep: could not remove it (lock file of a shared build that is gone)'* ]]
  [ -f "$R/$F--held.flock" ]
  run "$SCRIPTS/wt-cleanup.sh" --repo-dir "$S" --apply
  [[ "$output" == *$'build\t'"$R/$F--held.flock"$'\tremoved: '* ]]
  [ ! -e "$R/$F--held.flock" ]
  [ -f "$R/$F--two.flock" ]
}

@test "a run whose flock file was removed under it locks the file now at the path (#533)" {
  F=$(fp "$T/a") R="$T/build/shared"
  mkdir -p "$R"
  # The run opens the flock file; before its flock try, the file is unlinked and another one, held
  # by another run, takes the path. Its flock on the unlinked file must not count: it waits.
  touch "$T/next"
  hold_flock "$T/next"
  next=$(ino "$T/next")
  PERL_SWAP="$T/next" run --separate-stderr sb --class verify --name apk --dir "$T/a" --wait 0 -- mkapk
  [ "$status" -eq 75 ]
  [ -d "$T/swapped" ]
  [ "$(ino "$R/$F--apk.flock")" = "$next" ]
  [ ! -e "$R/$F--apk.lock" ]
  [ "$(runs)" = 0 ]
  touch "$T/unflock"
  wait "$flock_pid"
  # The same with a free file at the path: the run locks it and builds.
  rm -rf "$T/swapped"
  touch "$T/free"
  free=$(ino "$T/free")
  PERL_SWAP="$T/free" run sb --class verify --name apk --dir "$T/a" --wait 0 -- mkapk
  [ "$status" -eq 0 ]
  [ -d "$T/swapped" ]
  [[ "$(row)" == *$'\tbuilt\t'* ]]
  [ "$(ino "$R/$F--apk.flock")" = "$free" ]
  [ "$(runs)" = 1 ]
}

@test "the sweep removes a gone build's tombstones with its flock file, never as builds (#538)" {
  F=$(fp "$T/a") R="$T/build/shared"
  run sb --class verify --name one --dir "$T/a" -- mkapk
  [ "$status" -eq 0 ]
  # A killed run's tombstone of a build still there, and two of a build that is gone.
  mkdir -p "$R/$F--one.lock.dead.1.2" "$R/fp--gone.lock.dead.3.4" "$R/fp--gone.lock.dead.5.6"
  echo 3 >"$R/fp--gone.lock.dead.3.4/owner"
  touch "$R/fp--gone.flock"
  run "$SCRIPTS/wt-cleanup.sh" --repo-dir "$S"
  [ "$status" -eq 0 ]
  [[ "$output" == *$'build\t'"$R/fp--gone.lock.dead.3.4"$'\tremovable: tombstone of a build lock, its run killed (dry run'* ]]
  [[ "$output" == *$'build\t'"$R/fp--gone.lock.dead.5.6"$'\tremovable: tombstone'* ]]
  [[ "$output" == *$'build\t'"$R/fp--gone.flock"$'\tremovable: '* ]]
  [ "$(printf '%s\n' "$output" | grep -c -e "--one.lock.dead" -e "no completion marker" || true)" -eq 0 ]
  [ -d "$R/fp--gone.lock.dead.3.4" ]
  # A tombstone that cannot be removed keeps the flock file, for the next sweep.
  chmod a-w "$R"
  run "$SCRIPTS/wt-cleanup.sh" --repo-dir "$S" --apply
  chmod u+w "$R"
  [[ "$output" == *$'build\t'"$R/fp--gone.lock.dead.3.4"$'\tkeep: could not remove it (tombstone of a build lock)'* ]]
  [[ "$output" == *$'build\t'"$R/fp--gone.flock"$'\tkeep: could not remove it'* ]]
  [ -f "$R/fp--gone.flock" ]
  [ -d "$R/fp--gone.lock.dead.3.4" ]
  run "$SCRIPTS/wt-cleanup.sh" --repo-dir "$S" --apply
  [[ "$output" == *$'build\t'"$R/fp--gone.lock.dead.3.4"$'\tremoved: tombstone of a build lock, its run killed'* ]]
  [[ "$output" == *$'build\t'"$R/fp--gone.lock.dead.5.6"$'\tremoved: '* ]]
  [[ "$output" == *$'build\t'"$R/fp--gone.flock"$'\tremoved: '* ]]
  [ ! -e "$R/fp--gone.lock.dead.3.4" ]
  [ ! -e "$R/fp--gone.lock.dead.5.6" ]
  [ ! -e "$R/fp--gone.flock" ]
  # The build that is there keeps its tombstone (no run of the key has taken the flock since).
  [ -d "$R/$F--one.lock.dead.1.2" ]
  [ -d "$R/$F--one" ]
}

@test "usage errors exit 2 before building" {
  run sb --class verify --artifact /abs -- mkapk
  [ "$status" -eq 2 ]
  run sb --class verify --artifact ../up -- mkapk
  [ "$status" -eq 2 ]
  run sb --wait soon -- mkapk
  [ "$status" -eq 2 ]
  run sb --status
  [ "$status" -eq 2 ]
  run sb --class verify
  [ "$status" -eq 2 ]
  run sb --name
  [ "$status" -eq 2 ]
  run sb --dir "$T/none" -- mkapk
  [ "$status" -eq 2 ]
  [ "$(runs)" = 0 ]
}

@test "the sweep drops orphan flock files when no finished build is left (#533)" {
  R="$T/build/shared"
  mkdir -p "$R/fp--partial"
  touch "$R/fp--a.flock" "$R/fp--b.flock"
  run "$SCRIPTS/wt-cleanup.sh" --repo-dir "$S" --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *$'build\t'"$R/fp--a.flock"$'\tremoved: '* ]]
  [[ "$output" == *$'build\t'"$R/fp--b.flock"$'\tremoved: '* ]]
  [ ! -e "$R/fp--a.flock" ]
  [ ! -e "$R/fp--b.flock" ]
  [ ! -e "$R/fp--partial" ]
}

@test "a --name that reads as a lock, tombstone, lock file or staging dir is refused (#538)" {
  for n in x.lock x.lock.dead.1 x.flock x.tmp-1; do
    run sb --class verify --name "$n" --dir "$T/a" -- mkapk
    [ "$status" -eq 2 ]
    [[ "$output" == *"--name must not contain .lock, .flock or .tmp-: $n"* ]]
  done
}
