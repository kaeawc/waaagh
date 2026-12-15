#!/usr/bin/env bats
# hive-pool.sh (#718): one weighted fair share of the Hive account's slots, from demand beats in a
# pool directory and a saved hive_workers answer (fixture) or --running counts, on a fixed clock.
# Run: bats hive-pool.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  HP="$SCRIPTS/hive-pool.sh"
  POOL="$BATS_TEST_TMPDIR/pool"
  export ORCHESTRATE_STATE_DIR="$BATS_TEST_TMPDIR/state" ORCHESTRATE_NOW=1790510400   # 2026-09-27T12:00:00Z
  unset ORCHESTRATE_HIVE_POOL
  WORKERS="$SCRIPTS/testdata/hive/workers.txt"
}

hp() { "$HP" "$@" --pool "$POOL"; }
# beat REPO DEMAND [SECONDS-AGO]: publish a demand line, as of SECONDS-AGO before now.
beat() { ORCHESTRATE_NOW=$((ORCHESTRATE_NOW - ${3:-0})) "$HP" beat --repo "$1" --demand "$2" --pool "$POOL" >/dev/null; }

@test "beat writes one line per repository and replaces its own, under the pool lock" {
  run hp beat --repo o/a --demand 4
  [ "$status" -eq 0 ]
  [ "$output" = "beat o/a demand=4 at 2026-09-27T12:00:00Z" ]
  beat o/b 2
  ORCHESTRATE_NOW=1790510460 run hp beat --repo O/A --demand 1
  [ "$status" -eq 0 ]
  [ "$(cat "$POOL/demand")" = "$(printf 'o/b\tdemand=2\tbeat=2026-09-27T12:00:00Z\no/a\tdemand=1\tbeat=2026-09-27T12:01:00Z')" ]
  [ -e "$POOL/demand.lock" ]
  [ -z "$(find "$POOL" -name 'demand.tmp.*')" ]
}

@test "the pool directory comes from --pool, else ORCHESTRATE_HIVE_POOL, else the state root" {
  "$HP" beat --repo o/a --demand 1 >/dev/null
  [ -f "$ORCHESTRATE_STATE_DIR/hive-pool/demand" ]
  ORCHESTRATE_HIVE_POOL="$BATS_TEST_TMPDIR/env-pool" "$HP" beat --repo o/a --demand 1 >/dev/null
  [ -f "$BATS_TEST_TMPDIR/env-pool/demand" ]
}

@test "equal weights: max-min fair, and no repository gets more than its demand" {
  beat o/big 20; beat o/small 3
  run hp share --running o/big=6
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "o/big share=11 demand=20 running=6" ]
  [ "${lines[1]}" = "o/small share=3 demand=3 running=0" ]
  # The example in the issue.
  run hp report --repo o/small --running o/big=6
  [ "$output" = "hive: running 6/15 (o/big 6) share o/big 11 o/small 3 free o/small 3" ]
  # Both asking for little: neither gets more than it asked for; the rest stays unshared.
  beat o/big 2
  run hp share --running ""
  [ "${lines[0]}" = "o/small share=3 demand=3 running=0" ]
  [ "${lines[1]}" = "o/big share=2 demand=2 running=0" ]
}

@test "weights split the pool in proportion; a missing weight is 1" {
  beat o/a 50; beat o/b 50; beat o/c 50
  printf '# owner/repo weight\no/a 2\n\nO/B 1\n' >"$BATS_TEST_TMPDIR/w"; mkdir -p "$POOL"; mv "$BATS_TEST_TMPDIR/w" "$POOL/hive-weights"
  echo 17 >"$POOL/hive-cap"   # pool 16
  run hp share --running ""
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "o/a share=8 demand=50 running=0" ]
  [ "${lines[1]}" = "o/b share=4 demand=50 running=0" ]
  [ "${lines[2]}" = "o/c share=4 demand=50 running=0" ]
  echo 'o/a 0' >"$POOL/hive-weights"
  run hp share --running ""
  [ "$status" -eq 2 ]
  [[ "$output" == *"hive-weights"* ]]
}

@test "a stale beat (over 30 minutes) or zero demand gets 0, and its share goes to the others" {
  beat o/a 20; beat o/old 20 1801; beat o/idle 0
  run hp share --running o/old=2
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "o/a share=14 demand=20 running=0" ]
  [ "${lines[1]}" = "o/idle share=0 demand=0 running=0" ]
  [ "${lines[2]}" = "o/old share=0 demand=0 running=2" ]
  run hp free --repo o/old --running o/old=2
  [ "$output" = 0 ]
  run hp free --repo o/idle --running ""
  [ "$output" = 0 ]
  # Exactly 30 minutes is still fresh.
  beat o/old 20 1800
  run hp share --running ""
  [ "${lines[0]}" = "o/a share=7 demand=20 running=0" ]
  [ "${lines[1]}" = "o/old share=7 demand=20 running=0" ]
  # A repository with no beat at all has no share either.
  run hp free --repo o/never --running ""
  [ "$output" = 0 ]
}

@test "a repository over its share gets free 0, and nothing is taken from it" {
  beat o/a 20; beat o/b 20
  run hp free --repo o/a --running o/a=10,o/b=0
  [ "$status" -eq 0 ]
  [ "$output" = 0 ]
  run hp free --repo o/b --running o/a=10,o/b=0
  [ "$output" = 4 ]   # share 7, but only 14 - 10 left in the pool
  run hp report --repo o/a --running o/a=10
  [ "$output" = "hive: running 10/15 (o/a 10) share o/a 7 o/b 7 free o/a 0" ]
}

@test "a full account gives every repository free 0, reserve included" {
  beat o/a 5; beat o/b 5
  run hp free --repo o/b --running o/a=3,o/other=11
  [ "$status" -eq 0 ]
  [ "$output" = 0 ]   # 14 running = cap 15 - reserve 1
  echo 0 >"$POOL/hive-reserve"
  run hp free --repo o/b --running o/a=3,o/other=11
  [ "$output" = 1 ]
  run hp free --repo o/b --running o/a=3,o/other=20
  [ "$output" = 0 ]
}

@test "every repository with demand gets at least 1 while the pool allows, higher weight first" {
  for r in a b c d; do beat "o/$r" 9; done
  mkdir -p "$POOL"; echo 4 >"$POOL/hive-cap"   # pool 3 for 4 repositories
  echo 'o/d 2' >"$POOL/hive-weights"
  run hp share --running ""
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "o/a share=1 demand=9 running=0" ]
  [ "${lines[1]}" = "o/b share=1 demand=9 running=0" ]
  [ "${lines[2]}" = "o/d share=1 demand=9 running=0" ]
  [ "${lines[3]}" = "o/c share=0 demand=9 running=0" ]
  # A heavy weight does not starve a light one below its floor of 1.
  echo 'o/a 100' >"$POOL/hive-weights"; echo 16 >"$POOL/hive-cap"
  run hp share --running ""
  [ "${lines[0]}" = "o/a share=9 demand=9 running=0" ]
  [ "${lines[3]}" = "o/d share=2 demand=9 running=0" ]
  [[ "$output" != *"share=0"* ]]
}

@test "the hive_workers fixture: RUNNING and need-input count, IDLE, FAILED and ended do not" {
  # A title may hold " — ", and the repository's case does not matter.
  beat o/two 3; beat o/one 20
  run hp report --repo o/two --workers "$WORKERS"
  [ "$status" -eq 0 ]
  [ "$output" = "hive: running 5/15 (o/one 3, o/other 1, o/two 1) share o/one 11 o/two 3 free o/two 2" ]
  run hp share --workers "$WORKERS"
  [[ "$output" == *"o/other share=0 demand=0 running=1"* ]]
}

@test "a list cut by its limit: the header's need input + running is the total" {
  beat o/a 20
  printf '2 need input · 1 failed · 9 running · 40 idle\n[RUNNING] t — session-1 — o/a@b — just now\n9 more not shown (raise limit)\n' >"$BATS_TEST_TMPDIR/cut.txt"
  run hp report --repo o/a --workers "$BATS_TEST_TMPDIR/cut.txt"
  [ "$output" = "hive: running 11/15 (o/a 1) share o/a 14 free o/a 3" ]
  run hp report --running ""
  [ "$output" = "hive: running 0/15 share o/a 14" ]
}

@test "usage: commands, required flags and bad config exit 2; nothing is written" {
  run hp free --running o/a=1
  [ "$status" -eq 2 ]
  run hp share
  [ "$status" -eq 2 ]
  run hp share --workers "$WORKERS" --running o/a=1
  [ "$status" -eq 2 ]
  run hp share --running o/a=x
  [ "$status" -eq 2 ]
  run hp beat --repo o/a
  [ "$status" -eq 2 ]
  run hp beat --repo nope --demand 1
  [ "$status" -eq 2 ]
  run "$HP" launch
  [ "$status" -eq 2 ]
  [ ! -e "$POOL" ]
  mkdir -p "$POOL"; echo fifteen >"$POOL/hive-cap"
  run hp share --running ""
  [ "$status" -eq 2 ]
  [[ "$output" == *"hive-cap"* ]]
}

@test "a tab between repo and weight in hive-weights is read like a space (#718 review)" {
  beat o/a 50; beat o/b 50
  mkdir -p "$POOL"; printf "o/a\t3\no/b \t 1\n" >"$POOL/hive-weights"
  echo 9 >"$POOL/hive-cap"   # pool 8
  run hp share --running ""
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "o/a share=6 demand=50 running=0" ]
  [ "${lines[1]}" = "o/b share=2 demand=50 running=0" ]
}

@test "numbers from outside are bounded: a huge cap, demand or running count exits 2 and writes nothing (#718 review)" {
  run hp beat --repo o/a --demand 9223372036854775808
  [ "$status" -eq 2 ]
  run hp beat --repo o/a --demand 1001
  [ "$status" -eq 2 ]
  [ ! -e "$POOL/demand" ]
  run hp share --running o/a=99999999999999999999
  [ "$status" -eq 2 ]
  mkdir -p "$POOL"; echo 99999999999999999999 >"$POOL/hive-cap"
  run hp share --running ""
  [ "$status" -eq 2 ]
  [[ "$output" == *"hive-cap"* ]]
  # The largest cap allowed answers at once, with the loop bounded by what is asked for.
  echo 1000 >"$POOL/hive-cap"; beat o/a 2
  run hp share --running ""
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "o/a share=2 demand=2 running=0" ]
}

@test "a hive_workers header count over 1000 exits 2, as the usage header says (#750 review)" {
  beat o/a 2
  printf '0 need input · 99999999999999999999 running\n' >"$BATS_TEST_TMPDIR/huge.txt"
  run hp report --repo o/a --workers "$BATS_TEST_TMPDIR/huge.txt"
  [ "$status" -eq 2 ]
  [[ "$output" == *"a running count is a whole number up to 1000"* ]]
  printf '1001 need input · 0 running\n' >"$BATS_TEST_TMPDIR/over.txt"
  run hp free --repo o/a --workers "$BATS_TEST_TMPDIR/over.txt"
  [ "$status" -eq 2 ]
  printf '1000 need input · 0 running\n' >"$BATS_TEST_TMPDIR/max.txt"
  run hp free --repo o/a --workers "$BATS_TEST_TMPDIR/max.txt"
  [ "$status" -eq 0 ]
  [ "$output" = 0 ]
}

@test "the usage header says every count from outside is capped at 1000 (#725)" {
  run "$HP" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"cap, reserve, demand and every running count are whole numbers up to 1000"* ]]
}

@test "full: a 'Session limit reached' backoff gives free 0 and refuses take until it ends (#725)" {
  beat o/a 5
  run hp full --for 120
  [ "$status" -eq 0 ]
  [ "$output" = "full until 2026-09-27T12:02:00Z" ]
  [ "$(cat "$POOL/full")" = "until=1790510520" ]
  [ -z "$(find "$POOL" -name '*.tmp.*')" ]
  run hp free --repo o/a --running ""
  [ "$output" = 0 ]
  run hp report --repo o/a --running ""
  [ "$output" = "hive: running 0/15 share o/a 5 free o/a 0 full until 2026-09-27T12:02:00Z" ]
  run hp take --repo o/a --running ""
  [ "$status" -eq 4 ]
  [[ "$output" == *"no launch until 2026-09-27T12:02:00Z"* ]]
  [ ! -e "$POOL/launches" ]
  # A shorter backoff taken later never shortens the one already set.
  ORCHESTRATE_NOW=1790510460 run hp full --for 10
  [ "$output" = "full until 2026-09-27T12:02:00Z" ]
  # It ends on its own: at its end the pool answers as before.
  ORCHESTRATE_NOW=1790510520 run hp free --repo o/a --running ""
  [ "$output" = 5 ]
  ORCHESTRATE_NOW=1790510520 run hp report --running ""
  [ "$output" = "hive: running 0/15 share o/a 5" ]
}

@test "full: the default is 600 s; --for is 1 to 3600 and full takes no repository (#725)" {
  run hp full
  [ "$status" -eq 0 ]
  [ "$output" = "full until 2026-09-27T12:10:00Z" ]
  run hp full --for 0
  [ "$status" -eq 2 ]
  run hp full --for 3601
  [ "$status" -eq 2 ]
  run hp full --for soon
  [ "$status" -eq 2 ]
  run hp full --repo o/a
  [ "$status" -eq 2 ]
  run hp free --repo o/a --running "" --for 5
  [ "$status" -eq 2 ]
  # A full file that does not parse is no backoff.
  echo garbage >"$POOL/full"
  beat o/a 2
  run hp free --repo o/a --running ""
  [ "$output" = 2 ]
}

@test "take: a launch token counts against the share until it leaves the 60 s window or is released (#725)" {
  beat o/a 2
  beat o/b 9
  echo 5 >"$POOL/hive-cap"   # pool 4: o/a 2, o/b 2
  run hp take --repo o/a --running ""
  [ "$status" -eq 0 ]
  tok1=$output
  [ "${tok1%/*}" = "$POOL/launch" ]
  [ "$(cat "$tok1")" = "o/a 1790510400" ]
  run hp take --repo o/a --running ""
  [ "$status" -eq 0 ]
  tok2=$output
  # Hive's answer does not show the two launches yet; the pool counts them.
  run hp take --repo o/a --running ""
  [ "$status" -eq 4 ]
  [[ "$output" == *"no free Hive slot for o/a"* ]]
  [ "$(cat "$POOL/launches")" = "$(printf '1790510400\to/a\n1790510400\to/a')" ]
  # After 60 s a launch counts only while its token is held.
  run hp release --token "$tok1"
  [ "$status" -eq 0 ]
  [ "$output" = "released ${tok1##*/}" ]
  [ ! -e "$tok1" ]
  ORCHESTRATE_NOW=1790510460 run hp take --repo o/a --running ""
  [ "$status" -eq 0 ]
  ORCHESTRATE_NOW=1790510461 run hp take --repo o/a --running ""
  [ "$status" -eq 4 ]
  # The launches file keeps only the last 60 s.
  [ "$(cat "$POOL/launches")" = "$(printf '1790510460\to/a')" ]
  # A token not released expires 300 s after its take, and is swept.
  ORCHESTRATE_NOW=1790510700 run hp take --repo o/a --running ""
  [ "$status" -eq 0 ]
  [ ! -e "$tok2" ]
  [ -z "$(find "$POOL" -name '*.tmp.*')" ]
}

@test "take: two orchestrators on one host never both take the last slot (#725)" {
  beat o/a 1
  "$HP" take --repo o/a --running "" --pool "$POOL" >"$BATS_TEST_TMPDIR/t1" 2>&1 &
  p1=$!
  "$HP" take --repo o/a --running "" --pool "$POOL" >"$BATS_TEST_TMPDIR/t2" 2>&1 &
  p2=$!
  s1=0
  wait "$p1" || s1=$?
  s2=0
  wait "$p2" || s2=$?
  [ "$((s1 + s2))" -eq 4 ]
  [ "$(find "$POOL/launch" -name 'tok-*' | wc -l | tr -d ' ')" = 1 ]
}

@test "take: the pacer refuses with exit 5 after 20 launches in the last 60 s (#725)" {
  beat o/a 9
  mkdir -p "$POOL"
  for i in $(seq 0 19); do printf '%s\to/other\n' "$((ORCHESTRATE_NOW - i))"; done >"$POOL/launches"
  run hp take --repo o/a --running ""
  [ "$status" -eq 5 ]
  [[ "$output" == *"20 launches in the last 60 s"*"next at 2026-09-27T12:00:41Z"* ]]
  # 60 s after the oldest it leaves the window: 19 left, so the pacer lets it by; the share
  # (19 recent launches count as running) still says no.
  ORCHESTRATE_NOW=1790510441 run hp take --repo o/a --running ""
  [ "$status" -eq 4 ]
  echo 30 >"$POOL/hive-cap"
  ORCHESTRATE_NOW=1790510441 run hp take --repo o/a --running ""
  [ "$status" -eq 0 ]
  [ "$(wc -l <"$POOL/launches" | tr -d ' ')" = 20 ]
}

@test "take: a launch and token dated after now (a later clock took the last slot first) are live and kept (#750 review)" {
  beat o/a 1
  ORCHESTRATE_NOW=1790510401 run hp take --repo o/a --running ""
  [ "$status" -eq 0 ]
  tokb=$output
  run hp take --repo o/a --running ""
  [ "$status" -eq 4 ]
  [ -e "$tokb" ]
  [ "$(cat "$POOL/launches")" = "$(printf '1790510401\to/a')" ]
}

@test "take: 20 launches dated after now still hold the pacer, and none is dropped (#750 review)" {
  beat o/a 9
  mkdir -p "$POOL"
  for i in $(seq 1 20); do printf '%s\to/other\n' "$((ORCHESTRATE_NOW + 1))"; done >"$POOL/launches"
  run hp take --repo o/a --running ""
  [ "$status" -eq 5 ]
  [ "$(wc -l <"$POOL/launches" | tr -d ' ')" = 20 ]
}

@test "take and release: usage errors exit 2, a busy lock exits 3 (#725)" {
  run hp take --running ""
  [ "$status" -eq 2 ]
  run hp take --repo o/a
  [ "$status" -eq 2 ]
  run hp release
  [ "$status" -eq 2 ]
  run hp release --token /etc/passwd
  [ "$status" -eq 2 ]
  run hp release --token "$POOL/launch/tok-1-2-3" --repo o/a
  [ "$status" -eq 2 ]
  run hp free --repo o/a --running "" --token x
  [ "$status" -eq 2 ]
  [ ! -e "$POOL" ]
  # Another live process holds the pool lock: nothing is written.
  mkdir -p "$POOL/.lock"
  echo "$$" >"$POOL/.lock/pid"
  run hp full --for 60
  [ "$status" -eq 3 ]
  [ ! -e "$POOL/full" ]
}

@test "take: a token dated a day ahead (a clock stepped back) is stamped now and stops blocking by T+300 (#752)" {
  beat o/a 1
  mkdir -p "$POOL/launch"
  printf 'o/a %s\n' "$((ORCHESTRATE_NOW + 86400))" >"$POOL/launch/tok-future"
  printf '%s\to/a\n' "$((ORCHESTRATE_NOW + 86400))" >"$POOL/launches"
  run hp take --repo o/a --running ""
  [ "$status" -eq 4 ]
  [ "$(cat "$POOL/launch/tok-future")" = "o/a 1790510400" ]
  ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 299)) run hp take --repo o/a --running ""
  [ "$status" -eq 4 ]
  ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 300)) run hp take --repo o/a --running ""
  [ "$status" -eq 0 ]
  [ ! -e "$POOL/launch/tok-future" ]
}

@test "take: 20 launches dated a day ahead are stamped now and stop the pacer by T+60 (#752)" {
  beat o/a 9
  mkdir -p "$POOL"
  for i in $(seq 1 20); do printf '%s\to/other\n' "$((ORCHESTRATE_NOW + 86400))"; done >"$POOL/launches"
  run hp take --repo o/a --running ""
  [ "$status" -eq 5 ]
  [ "$(wc -l <"$POOL/launches" | tr -d ' ')" = 20 ]
  ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 59)) run hp take --repo o/a --running ""
  [ "$status" -eq 5 ]
  ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 60)) run hp take --repo o/a --running ""
  [ "$status" -eq 0 ]
}

@test "take: a launch dated 300 s ahead is not clamped; one 301 s ahead is (#752)" {
  beat o/a 9
  mkdir -p "$POOL"
  printf '%s\to/other\n' "$((ORCHESTRATE_NOW + 300))" >"$POOL/launches"
  run hp take --repo o/a --running ""
  [ "$status" -eq 0 ]
  [ "$(head -n 1 "$POOL/launches")" = "$(printf '%s\to/other' "$((ORCHESTRATE_NOW + 300))")" ]
  printf '%s\to/other\n' "$((ORCHESTRATE_NOW + 301))" >"$POOL/launches"
  run hp take --repo o/a --running ""
  [ "$status" -eq 0 ]
  [ "$(head -n 1 "$POOL/launches")" = "$(printf '%s\to/other' "$ORCHESTRATE_NOW")" ]
}

@test "full: an end a day ahead is read as an hour ahead (#752)" {
  beat o/a 1
  printf 'until=%s\n' "$((ORCHESTRATE_NOW + 86400))" >"$POOL/full"
  run hp take --repo o/a --running ""
  [ "$status" -eq 4 ]
  [[ "$output" == *"no launch until 2026-09-27T13:00:00Z"* ]]
  run hp full --for 10
  [ "$output" = "full until 2026-09-27T13:00:00Z" ]
  [ "$(cat "$POOL/full")" = "until=1790514000" ]
}
