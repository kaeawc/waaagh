# Test side of orch_pause (_lib.sh, #482): replay a chosen interleaving of real script steps.
# `load pause_helper` in a suite. Each racing process gets its own pause dir, passed to it as
# ORCHESTRATE_PAUSE="POINT[,POINT...]:DIR":
#   d=$(pause_dir a)                                      # $BATS_TEST_TMPDIR/pause/a
#   ORCHESTRATE_PAUSE="lock.read-pid:$d" script.sh & 
#   pause_await "$d" lock.read-pid                        # a is at the point (paused)
#   pause_release "$d" lock.read-pid                      # let a pass it once
# A trace from the model becomes a sequence of pause_await and pause_release calls; the order of
# the releases is the interleaving. Call pause_release_all on every dir in teardown, so a failed
# test leaves no process waiting out its timeout.

# pause_dir NAME: make and print a fresh pause dir for one process.
pause_dir() {
  local d="$BATS_TEST_TMPDIR/pause/$1"
  mkdir -p "$d" && echo "$d"
}
# pause_await DIR POINT [N]: wait (10 s at most) until a process has reached POINT N times in all
# (default 1). Fails with a message on timeout.
pause_await() {
  local d=$1 p=$2 n=${3:-1} i c
  for ((i = 0; i < 200; i++)); do
    c=0
    [[ ! -f "$d/$p.reached" ]] || c=$(wc -l <"$d/$p.reached")
    ((c >= n)) && return 0
    sleep 0.05
  done
  echo "pause_await: $d/$p reached $c of $n times in 10 s" >&2
  return 1
}
# pause_release DIR POINT [N]: wait for the Nth arrival at POINT (default 1), then let one waiter
# pass. Opened read-write, so the write never blocks.
pause_release() {
  pause_await "$1" "$2" "${3:-1}" || return 1
  printf 'go\n' 1<>"$1/$2.go"
}
# pause_release_all DIR: let every waiter in DIR pass (teardown).
pause_release_all() {
  local f
  for f in "$1"/*.go; do [[ ! -p "$f" ]] || printf 'go\ngo\ngo\ngo\n' 1<>"$f"; done
}
# pause_assert_no_timeout DIR: no pause point in DIR timed out (the schedule was really followed).
pause_assert_no_timeout() {
  local f
  for f in "$1"/*.timeout; do [[ ! -e "$f" ]] || { echo "pause point timed out: $f" >&2; return 1; }; done
}
