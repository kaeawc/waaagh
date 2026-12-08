#!/usr/bin/env bats
# reship.sh (#414): a ship verdict carried over base merges that bring in nothing else, whoever
# made them. Real git (an origin, a PR branch, local merges); review-ledger.sh is the real one.
# review-ledger.sh delta (#444), on the same fixture: how far a hand-made merge moved the PR's patch.
# Run: bats reship.bats

bats_require_minimum_version 1.5.0

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  T=$BATS_TEST_TMPDIR
  export ORCHESTRATE_STATE_DIR="$T/state" ORCHESTRATE_NOW=1795000000 ORCHESTRATE_READ_SLEEP=0
  unset ORCHESTRATE_REVIEW_POST
  git init -q --bare "$T/origin.git"
  git clone -q "$T/origin.git" "$T/w" 2>/dev/null
  cd "$T/w"
  git config user.email t@example.com; git config user.name tester
  printf 'a\n' >a; printf 'b\n' >b; git add -A; git commit -qm init; git push -q origin HEAD:main
  git checkout -qb feature; printf 'feature\n' >f; git add f; git commit -qm feature
  R=$(git rev-parse HEAD)
  git push -q origin feature
  # main moves on (a file the PR does not touch)
  git checkout -q main; printf 'b2\n' >b; git commit -qam "main moves"; git push -q origin main
  git checkout -q feature
  export ORCHESTRATE_GIT_DIR="$T/w"
  # gh: the default branch is main; PR 1 targets $T/pbase (default main).
  mkdir -p "$T/bin"
  cat >"$T/bin/gh" <<'STUB'
#!/usr/bin/env bash
all="$*"; all=${all% --include}
case "$all" in
  "api repos/o/r") echo '{"default_branch":"main"}' ;;
  "api repos/o/r/pulls/1") jq -n --arg b "$(cat "$BATS_TEST_TMPDIR/pbase" 2>/dev/null || echo main)" --arg h "$(cat "$BATS_TEST_TMPDIR/phead" 2>/dev/null || echo 0000000)" '{base: {ref: $b}, head: {sha: $h}}' ;;
  *) echo "unexpected gh call: $all" >&2; exit 9 ;;
esac
STUB
  chmod +x "$T/bin/gh"; export PATH="$T/bin:$PATH"
}
ship() { "$SCRIPTS/review-ledger.sh" record --repo o/r --pr 1 --verdict ship --head "$1" >/dev/null; }
rs() { run "$SCRIPTS/reship.sh" --repo o/r --pr 1 "$@"; }

@test "a clean local merge of main is reshipped and the ledger says why" {
  ship "$R"
  git merge -q --no-edit origin/main
  H=$(git rev-parse HEAD)
  rs --head "$H" --dry-run
  [ "$status" -eq 0 ]
  [ "$output" = "would reship #1 ${H:0:9} (from ${R:0:9})" ]
  rs --head "$H"
  [ "$status" -eq 0 ]
  [ "$output" = "reshipped #1 ${H:0:9} (from ${R:0:9})" ]
  run "$SCRIPTS/review-ledger.sh" latest --repo o/r --pr 1
  [[ "$output" == *$'\tship\t'"$H"$'\treship: only clean merges of main since '"${R:0:9}"* ]]
  rs --head "$H"
  [ "$output" = "covered #1 ${H:0:9}: same head" ]
}

@test "a merge that changes anything else, or a plain commit, is refused (exit 3)" {
  ship "$R"
  git merge -q --no-commit origin/main; printf 'sneaky\n' >>a; git add a; git commit -qm "merge plus an edit"
  rs --head "$(git rev-parse HEAD)"
  [ "$status" -eq 3 ]
  [[ "$output" == "refused #1: "*"changes more than the merge of main" ]]
  git reset -q --hard "$R"; printf 'more\n' >>f; git commit -qam "more work"
  rs --head "$(git rev-parse HEAD)"
  [ "$status" -eq 3 ]
  [[ "$output" == "refused #1: "*"is not a two-parent merge" ]]
}

@test "no ship verdict, a ship with no head, or a fix-first is refused" {
  git merge -q --no-edit origin/main; H=$(git rev-parse HEAD)
  rs --head "$H"
  [ "$status" -eq 3 ]
  [ "$output" = "refused #1: no review verdict recorded" ]
  "$SCRIPTS/review-ledger.sh" record --repo o/r --pr 1 --verdict ship >/dev/null
  rs --head "$H"
  [ "$output" = "refused #1: the ship verdict was recorded without --head" ]
  "$SCRIPTS/review-ledger.sh" record --repo o/r --pr 1 --verdict fix-first --head "$R" >/dev/null
  rs --head "$H"
  [ "$status" -eq 3 ]
  [ "$output" = "refused #1: the latest verdict is fix-first, not ship" ]
  run "$SCRIPTS/reship.sh" --pr x
  [ "$status" -eq 2 ]
}

@test "review #429: a merge of another branch, a PR off the default branch, an unfetchable base, a review-ship hold" {
  ship "$R"
  # A clean merge of a branch that is not the base, holding an unreviewed commit.
  git checkout -qb scratch origin/main; printf 'u\n' >u; git add u; git commit -qm unreviewed; git push -q origin scratch
  git checkout -q feature; git merge -q --no-edit scratch; H=$(git rev-parse HEAD)
  rs --head "$H"
  [ "$status" -eq 3 ]
  [[ "$output" == "refused #1: "*"does not merge main" ]]
  echo scratch >"$BATS_TEST_TMPDIR/pbase"
  rs --head "$H"
  [ "$status" -eq 3 ]
  [ "$output" = "refused #1: the PR targets scratch, not the default branch main" ]
  rm "$BATS_TEST_TMPDIR/pbase"
  git reset -q --hard "$R"; git merge -q --no-edit origin/main; H=$(git rev-parse HEAD)
  "$SCRIPTS/hold.sh" add --repo o/r --pr 1 --until review-ship --reason "owner wants a fresh look" >/dev/null
  rs --head "$H"
  [ "$status" -eq 3 ]
  [[ "$output" == "refused #1: a review-ship hold asks for a fresh review"* ]]
  "$SCRIPTS/hold.sh" release --repo o/r --pr 1 >/dev/null
  git remote set-url origin "$BATS_TEST_TMPDIR/nowhere.git"
  run --separate-stderr "$SCRIPTS/reship.sh" --repo o/r --pr 1 --head "$H"
  [ "$status" -eq 4 ]
  [[ "$stderr" == *"could not be fetched"* ]]
}

@test "review #429: a verdict recorded while checking wins; R not an ancestor is refused" {
  ship "$R"
  git merge -q --no-edit origin/main; H=$(git rev-parse HEAD)
  # review-ledger.sh whose second `latest` answer differs (a fix-first landed meanwhile).
  ST="$BATS_TEST_TMPDIR/stubs"; mkdir -p "$ST"
  cat >"$ST/review-ledger.sh" <<STUB
#!/usr/bin/env bash
if [ "\$1" = latest ]; then
  n=\$(( \$(cat "$BATS_TEST_TMPDIR/latest-n" 2>/dev/null || echo 0) + 1 )); echo "\$n" >"$BATS_TEST_TMPDIR/latest-n"
  if [ "\$n" -eq 1 ]; then printf 't\t1\tship\t$R\t-\n'; else printf 't\t1\tfix-first\t$R\t-\n'; fi
else echo "record \$*" >>"$BATS_TEST_TMPDIR/records"; fi
STUB
  chmod +x "$ST/review-ledger.sh"
  ORCHESTRATE_SCRIPTS_DIR="$ST" rs --head "$H"
  [ "$status" -eq 3 ]
  [ "$output" = "refused #1: the review ledger changed while checking (now: fix-first)" ]
  [ ! -e "$BATS_TEST_TMPDIR/records" ]
  # A reviewed head the new head does not descend from.
  git checkout -q --orphan other; git rm -rqf .; printf 'x\n' >x; git add x; git commit -qm other
  rs --head "$(git rev-parse HEAD)"
  [ "$status" -eq 3 ]
  [[ "$output" == "refused #1: "*"is not an ancestor of"* ]]
}

delta() { run "$SCRIPTS/review-ledger.sh" delta --repo o/r --pr 1 "$@"; }
# merge_by_hand: merge origin/main, then let the caller's edits into the merge commit.
merge_by_hand() { git merge -q --no-commit origin/main || true; }

@test "delta #444: a clean base merge is same, from the PR's head on GitHub or --head" {
  ship "$R"
  git merge -q --no-edit origin/main; H=$(git rev-parse HEAD)
  git rev-parse HEAD >"$BATS_TEST_TMPDIR/phead"
  delta
  [ "$status" -eq 0 ]
  [ "$output" = same ]
  delta --head "$R"
  [ "$output" = same ]
}

# pr_then_hand_merge CMD...: the PR commits what the caller staged and is shipped at it; main moves
# on (a file the PR does not touch) and the branch merges it by hand, CMD editing the merge.
pr_then_hand_merge() {
  git commit -qm "pr change"; R2=$(git rev-parse HEAD); ship "$R2"
  git checkout -q main; git pull -q origin main; printf 'z\n' >>zz; git add zz; git commit -qm z; git push -q origin main
  git checkout -q feature; merge_by_hand; "$@"; git add -A; git commit -qm "merge main by hand"; H=$(git rev-parse HEAD)
}
# on_main CMD...: main gains what CMD writes; the PR branch merges it cleanly.
on_main() {
  git checkout -q main; git pull -q origin main; "$@"; git add -A; git commit -qm "main"; git push -q origin main
  git checkout -q feature; git merge -q --no-edit origin/main
}
seqf() { local f=$1; shift; printf '%s\n' "$@" >"$f"; }
no_edit() { :; }

@test "delta #444: a one-line doc adaptation is small 1 with its interdiff; ORCHESTRATE_DELTA_SMALL is base 10" {
  on_main seqf d.md $(seq 1 30)
  sed -i.bak 's/^20$/20 see feature.sh/' d.md; rm d.md.bak; git add d.md
  adapt() { seqf d.md $(seq 1 19) "20 see feature-renamed.sh" $(seq 21 30); }
  pr_then_hand_merge adapt
  delta --head "$H"
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "small 1" ]
  [ "${lines[1]}" = "=== d.md" ]
  [[ "$output" == *"< +20 see feature.sh"*"> +20 see feature-renamed.sh"* ]]
  ORCHESTRATE_DELTA_SMALL=0 delta --head "$H"
  [ "${lines[0]}" = large ]
  [ "${lines[1]}" = "=== d.md" ]
  ORCHESTRATE_DELTA_SMALL=01 delta --head "$H"
  [ "${lines[0]}" = "small 1" ]
  ORCHESTRATE_DELTA_SMALL=08 delta --head "$H"
  [ "${lines[0]}" = "small 1" ]
}

@test "delta #444: the same lines in another place or context are small with a positioned interdiff, never same or small 0" {
  # A guard moved to an identical-looking block.
  blocks() { local b; for b in alpha beta; do printf 'ctx1\nctx2\nctx3\nMARK\n'; [ "$b" != "$1" ] || echo check_auth; printf 'ctx4\nctx5\nctx6\n'; done; }
  on_main eval 'blocks none >blk'
  blocks alpha >blk; git add blk
  pr_then_hand_merge eval 'blocks beta >blk'
  delta --head "$H"
  [ "${lines[0]}" = "small 1" ]
  [ "${lines[1]}" = "=== blk (same lines, other place or context)" ]
  [[ "$output" == *"< @@ -2,6 +2,7 @@"*"> @@ -9,6 +9,7 @@"* ]]
  # A line moved elsewhere in its file.
  git reset -q --hard "$R"; on_main seqf m $(seq 1 40)
  seqf m $(seq 1 10) guard $(seq 11 40); git add m
  pr_then_hand_merge seqf m $(seq 1 30) guard $(seq 31 40)
  delta --head "$H"
  [ "${lines[0]}" = "small 1" ]
  [[ "$output" == *"< @@ -8,6 +8,7 @@"*"> @@ -28,6 +28,7 @@"* ]]
  # A 40-line block moved counts its 40 lines: large, never small 1.
  git reset -q --hard "$R"; on_main seqf m $(seq 1 200)
  seqf m $(seq 1 20) $(seq -f 'block%g' 1 40) $(seq 21 200); git add m
  pr_then_hand_merge seqf m $(seq 1 150) $(seq -f 'block%g' 1 40) $(seq 151 200)
  delta --head "$H"
  [ "${lines[0]}" = large ]
  [[ "$output" == *"+block40"* ]]
}

@test "delta #444: a content line starting -- or ++ is content, not a header" {
  on_main seqf q.sql "select 1;" "-- keep" "select 2;" "++ x"
  seqf q.sql "select 1;" "select 2;"; git add q.sql
  pr_then_hand_merge seqf q.sql "select 1;" "-- keep" "select 2;" "++ y"
  delta --head "$H"
  [ "${lines[0]}" = "small 2" ]
  [[ "$output" == *"< --- keep"* ]]
  [[ "$output" == *"> +++ y"* ]]
}

@test "delta #444: from a subdirectory, and for a non-ASCII or quoted file name, a changed line is never same" {
  mkdir sub; echo x >sub/k; seqf "café.sh" "risky=1"; seqf "it's a b.sh" "risky=1"; git add -A
  pr_then_hand_merge eval 'seqf "café.sh" "risky=0"; seqf "it'"'"'s a b.sh" "risky=0"'
  delta --head "$H"
  [ "${lines[0]}" = "small 2" ]
  [[ "$output" == *"=== café.sh"* && "$output" == *"=== it's a b.sh"* ]]
  cd sub
  ORCHESTRATE_GIT_DIR="" delta --head "$H"
  [ "${lines[0]}" = "small 2" ]
  unset ORCHESTRATE_GIT_DIR
  delta --head "$H"
  [ "${lines[0]}" = "small 2" ]
}

@test "delta #444: a dropped file or hunk, or a changed binary, is large with a reason; a changed mode is small" {
  seqf g $(seq 1 15); { printf '\0'; head -c 99 /dev/urandom; } >bin.dat; git add g bin.dat
  pr_then_hand_merge git rm -q g
  delta --head "$H"
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = large ]
  [[ "${lines[1]}" == "the PR changes a different set of files"* ]]
  git reset -q --hard "$R2"; merge_by_hand; seqf g 1 2; git add g; git commit -qm "merge, g cut"
  delta --head "$(git rev-parse HEAD)"
  [ "${lines[0]}" = large ]
  [ "${lines[1]}" = "=== g" ]
  git reset -q --hard "$R2"; merge_by_hand; { printf '\0'; head -c 99 /dev/urandom; } >bin.dat; git add bin.dat; git commit -qm "merge, bin replaced"
  delta --head "$(git rev-parse HEAD)"
  [ "$output" = "large"$'\n'"binary file bin.dat differs" ]
  git reset -q --hard "$R2"; merge_by_hand; chmod +x g; git add g; git commit -qm "merge, g executable"
  delta --head "$(git rev-parse HEAD)"
  [ "${lines[0]}" = "small 1" ]
  [[ "$output" == *"> new file mode 100755"* ]]
}

@test "delta #444: no ship verdict, a ship with no head, or an unreadable PR, fetch or commit is unverified (exit 8)" {
  git merge -q --no-edit origin/main; H=$(git rev-parse HEAD)
  delta --head "$H"
  [ "$status" -eq 8 ]
  [ "$output" = "unverified: PR 1: no review verdict recorded" ]
  "$SCRIPTS/review-ledger.sh" record --repo o/r --pr 1 --verdict ship >/dev/null
  delta --head "$H"
  [ "$status" -eq 8 ]
  [ "$output" = "unverified: PR 1: the ship verdict was recorded without --head" ]
  "$SCRIPTS/review-ledger.sh" record --repo o/r --pr 1 --verdict fix-first --head "$R" >/dev/null
  delta --head "$H"
  [ "$output" = "unverified: PR 1: the latest verdict is fix-first, not ship" ]
  ship "$R"
  delta
  [ "$status" -eq 8 ]
  [[ "$output" == "unverified: PR 1: the head 0000000 is not in "*/w ]]
  echo "" >"$BATS_TEST_TMPDIR/pbase"
  delta
  [ "$output" = "unverified: PR 1: the PR's base or head could not be read" ]
  rm "$BATS_TEST_TMPDIR/pbase"
  ship deadbeef
  delta --head "$H"
  [[ "$output" == "unverified: PR 1: the reviewed head deadbeef is not in "*/w ]]
  git checkout -q --orphan other; git rm -rqf .; printf 'x\n' >x; git add x; git commit -qm other; O=$(git rev-parse HEAD)
  ship "$O"
  delta --head "$H"
  [ "$output" = "unverified: PR 1: ${O:0:9} has no merge base with origin/main" ]
  ship "$R"
  delta --head "$O"
  [ "$output" = "unverified: PR 1: ${O:0:9} has no merge base with origin/main" ]
  run "$SCRIPTS/review-ledger.sh" record --repo o/r --pr 2 --verdict ship --head "$R"
  run "$SCRIPTS/review-ledger.sh" delta --repo o/r --pr 2 --head "$H"
  [ "$status" -eq 8 ]
  [ "$output" = "unverified: PR 2: the PR could not be read" ]
  git remote set-url origin "$BATS_TEST_TMPDIR/nowhere.git"
  delta --head "$H"
  [ "$status" -eq 8 ]
  [[ "$output" == "unverified: PR 1: origin/main could not be fetched into "*/w ]]
  mkdir "$T/nogit"
  ORCHESTRATE_GIT_DIR="$T/nogit" delta --head "$H"
  [ "$output" = "unverified: PR 1: $T/nogit is not in a git work tree" ]
  delta --head nothex
  [ "$status" -eq 2 ]
  ORCHESTRATE_DELTA_SMALL=1234567890 delta --head "$H"
  [ "$status" -eq 2 ]
  ORCHESTRATE_DELTA_SMALL=x delta --head "$H"
  [ "$status" -eq 2 ]
  [[ "$output" == *"ORCHESTRATE_DELTA_SMALL must be a whole number"* ]]
}
