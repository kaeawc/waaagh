#!/usr/bin/env bats
# dev/lane-safety-spec.sh (#640): every example command of lane-safety.md is a corpus row tagged
# spec:<line>, and lane-safety.sh agrees with each. The real contract, corpus and hook must pass;
# small docs, corpora and stub hooks show each finding: an example with no row, a row whose example
# moved or went, a disagreement, a known disagreement filed and one the hook has since fixed.
# Under bashcov's xtrace every real hook call is slow (a shard timed out on them): there the tests
# that judge with the real hook check the rows only (--no-judge), and the rest use stub hooks.
# Run: bats dev-lane-safety-spec.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  ROOT="$(cd "$SCRIPTS/../../.." && pwd)"
  LINT=$ROOT/dev/lane-safety-spec.sh
  T=$BATS_TEST_TMPDIR
  unset LANE_SAFETY
  # A small contract: an example per verdict, a fragment, an option, a span over two lines.
  cat >"$T/doc.md" <<'EOF'
# Contract
`rm -rf ~` is denied, and `rm -r` is a fragment; `-mindepth 1` an option.
| `echo x \| tee <lane>/f` | allow |
In a lane `rm -rf ../x` is denied, as is ``find . -name '*' -delete``, and `kill
4242` is allowed. `xargs rm ...` asks outside a lane.
EOF
  printf '# spans that are no example\nrm -r\n' >"$T/frags"
  {
    printf '# cmd\tcwd\texpected\trule\tsource\n'
    printf 'rm -rf ~\tmain\tdeny\trm-protected\tspec:2\n'
    printf 'echo x | tee <lane>/f\tlane\tallow\ttee\tspec:3\n'
    printf 'rm -rf ../x\tlane\tdeny\trm-lane\tspec:4\n'
    printf "find . -name '*' -delete\tlane\tdeny\tfind-delete\tspec:4\n"
    printf 'kill 4242\tlane\tallow\tkill-literal\tspec:4\n'
    printf 'xargs rm -f\tmain\task\txargs-rm\tspec:5\n'
    printf 'a row from elsewhere\tlane\tallow\tother\toracle\n'
  } >"$T/corpus.tsv"
}

# traced: bashcov's xtrace is on, so the real hook is not called.
traced() { [[ "${SHELLOPTS:-}" == *xtrace* ]]; }

lint() { run "$LINT" --doc "$T/doc.md" --corpus "$T/corpus.tsv" --fragments "$T/frags" --known "$T/known.tsv" -j 2 "$@"; }

# stub NAME DECISION: a hook that answers DECISION (allow: no output) to every command.
stub() {
  if [[ "$2" == allow ]]; then printf '#!/bin/sh\ncat >/dev/null\n' >"$T/$1"
  else printf '#!/bin/sh\ncat >/dev/null\nprintf %%s "{\\"hookSpecificOutput\\":{\\"permissionDecision\\":\\"%s\\"}}"\n' "$2" >"$T/$1"; fi
  chmod +x "$T/$1"
}

@test "the real contract: every example has a row and the hook agrees with each" {
  if traced; then
    run "$LINT" --no-judge
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *" spec rows, not judged; 0 findings"* ]]
    return
  fi
  run "$LINT"
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"lane-safety-spec: "*" spec rows, 0 disagreements, "*"; 0 findings"* ]]
}

@test "--no-judge: the rows against the doc only, no hook call" {
  printf '#!/bin/sh\nexit 3\n' >"$T/broken"; chmod +x "$T/broken"
  LANE_SAFETY=$T/broken lint --no-judge
  [ "$status" -eq 0 ]
  [[ "$output" == *"7 spans, 6 spec rows, not judged; 0 findings"* ]]
  printf 'Also `rm -rf /` is denied.\n' >>"$T/doc.md"
  LANE_SAFETY=$T/broken lint --no-judge
  [ "$status" -eq 1 ]
  [[ "$output" == *'spec:6: no corpus row for the example `rm -rf /`'* ]]
}

@test "--list: code spans holding a blank, options left out, a line break one blank, \\| a pipe" {
  lint --list
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf '2\trm -rf ~\n2\trm -r\n3\techo x | tee <lane>/f\n4\trm -rf ../x\n4\tfind . -name '"'*'"' -delete\n4\tkill 4242\n5\txargs rm ...')" ]
}

@test "the small contract passes with the real hook" {
  if traced; then lint --no-judge; [ "$status" -eq 0 ]; return; fi
  lint
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"6 spec rows, 0 disagreements"* ]]
}

@test "an example with no row fails, naming its line; a fragment needs none" {
  printf 'Also `rm -rf /` is denied, and `touch x` is a fragment.\n' >>"$T/doc.md"
  printf 'touch x\n' >>"$T/frags"
  lint --no-judge
  [ "$status" -eq 1 ]
  [[ "$output" == *'spec:6: no corpus row for the example `rm -rf /`'* ]]
  [[ "$output" != *'touch x'* ]]
  [[ "$output" == *"1 findings"* ]]
}

@test "a row whose example moved names the line it is on now, and --fix-lines moves it" {
  sed -i.bak '1a\
A new line.' "$T/doc.md"
  lint --no-judge
  [ "$status" -eq 1 ]
  [[ "$output" == *'corpus.tsv:2: spec:2 holds no span of the row`s command `rm -rf ~` (it is on line 3 now; --fix-lines moves it if the lines around it moved the same way)'* ]]
  [[ "$output" == *'spec:3: no corpus row for the example `rm -rf ~`'* ]]
  lint --fix-lines --no-judge
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"moved 6 rows"* ]]
  grep -q $'^rm -rf ~\tmain\tdeny\trm-protected\tspec:3$' "$T/corpus.tsv"
  grep -q $'^a row from elsewhere\tlane\tallow\tother\toracle$' "$T/corpus.tsv"
}

@test "a row whose example is gone from the doc fails; a fragment anchors only a whole match" {
  printf 'rm -r -f x\tlane\tallow\trm\tspec:2\n' >>"$T/corpus.tsv"
  printf 'rm -r\tlane\tallow\trm\tspec:2\n' >>"$T/corpus.tsv"
  lint --no-judge
  [ "$status" -eq 1 ]
  [[ "$output" == *'corpus.tsv:9: spec:2 holds no span of the row`s command `rm -r -f x` (the example is gone from the doc)'* ]]
  [[ "$output" != *'corpus.tsv:10:'* ]]
}

@test "a hook that disagrees fails with each row; a filed disagreement passes; a fixed one fails" {
  stub allow allow
  LANE_SAFETY=$T/allow lint
  [ "$status" -eq 1 ]
  [[ "$output" == *'corpus.tsv:2: spec:2 (main) `rm -rf ~`: doc says deny, the hook says allow [rm-protected]'* ]]
  [[ "$output" == *'corpus.tsv:7: spec:5 (main) `xargs rm -f`: doc says ask, the hook says allow [xargs-rm]'* ]]
  [[ "$output" == *"4 disagreements"* ]]
  [[ "$output" != *'tee <lane>/f`: doc'* && "$output" != *'from elsewhere'* ]]
  {
    printf 'spec:2\tmain\trm -rf ~\tallow\t#9001\n'
    printf 'spec:4\tlane\trm -rf ../x\tallow\t#9002\n'
    printf "spec:4\tlane\tfind . -name '*' -delete\tallow\t#9003\n"
    printf 'spec:5\tmain\txargs rm -f\tallow\t#9004\n'
  } >"$T/known.tsv"
  LANE_SAFETY=$T/allow lint
  [ "$status" -eq 0 ]
  [[ "$output" == *'known: spec:2 (main) `rm -rf ~`: doc says deny, hook says allow (#9001)'* ]]
  [[ "$output" == *"0 disagreements, 4 known"* ]]
  # A hook that denies agrees with three of them: each is now stale; the fourth (doc: ask) is a
  # disagreement again, as the hook no longer answers the decision filed.
  stub deny deny
  LANE_SAFETY=$T/deny lint
  [ "$status" -eq 1 ]
  [[ "$output" == *'corpus.tsv:2: spec:2 (main) `rm -rf ~`: the hook now agrees (deny); drop it from the known file (#9001)'* ]]
  [[ "$output" == *'corpus.tsv:7: spec:5 (main) `xargs rm -f`: doc says ask, the hook says deny [xargs-rm]'* ]]
  # Three stale entries, xargs, and the two rows the doc allows (tee, kill 4242).
  [[ "$output" == *"3 disagreements, 0 known; 6 findings"* ]]
}

@test "a hook that fails is a disagreement, never an allow" {
  printf '#!/bin/sh\nexit 3\n' >"$T/broken"; chmod +x "$T/broken"
  LANE_SAFETY=$T/broken lint
  [ "$status" -eq 1 ]
  [[ "$output" == *'`kill 4242`: doc says allow, the hook says error'* ]]
}

@test "a row with an unknown cwd class or decision, or no rule id, fails" {
  printf 'rm -rf ~\thome\tdeny\tx\tspec:2\n' >>"$T/corpus.tsv"
  printf 'rm -rf ~\tmain\tmaybe\tx\tspec:2\n' >>"$T/corpus.tsv"
  printf 'rm -rf ~\tmain\tdeny\t\tspec:2\n' >>"$T/corpus.tsv"
  lint --no-judge
  [ "$status" -eq 1 ]
  [[ "$output" == *"corpus.tsv:9: unknown cwd class 'home'"* ]]
  [[ "$output" == *"corpus.tsv:10: unknown decision 'maybe'"* ]]
  [[ "$output" == *"corpus.tsv:11: no rule id"* ]]
}

@test "the fixture: <lane> and <checkout> are paths, and @plain and @brackets pick their sandboxes" {
  printf 'Spans: `rm -rf <lane>/hm/.ssh`, `find <lane> -exec rm -rf {}/build \\;`, `rm -rf "<lane>/[h]x/l/.ssh"`, `ln -s <checkout> nl`.\n' >>"$T/doc.md"
  {
    printf 'rm -rf <lane>/hm/.ssh\tlane\tdeny\tsymlink\tspec:6\n'
    # {}/build reaches hm/build, which is $HOME/build, in the lane with links out; not in a plain one.
    printf 'find <lane> -exec rm -rf {}/build \\;\tlane\tallow\tfind@plain\tspec:6\n'
    printf 'find <lane> -exec rm -rf {}/build \\;\tlane\tdeny\tfind\tspec:6\n'
    printf 'rm -rf "<lane>/[h]x/l/.ssh"\tlane\tdeny\tglob-literal@brackets\tspec:6\n'
    printf 'ln -s <checkout> nl\tlane\tdeny\tln\tspec:6\n'
  } >>"$T/corpus.tsv"
  if traced; then lint --no-judge; [ "$status" -eq 0 ]; return; fi
  lint
  echo "$output"
  [ "$status" -eq 0 ]
}

@test "usage: an unknown flag, a missing file or a bad -j exits 2" {
  run "$LINT" --frob
  [ "$status" -eq 2 ]
  [[ "$output" == *"unknown argument: --frob"* ]]
  run "$LINT" --doc "$T/nope.md"
  [ "$status" -eq 2 ]
  [[ "$output" == *"no such file"* ]]
  run "$LINT" -j 0
  [ "$status" -eq 2 ]
}

@test "the fixture's git ignores the caller's config: a signing global config still exits 0" {
  printf '`rm -rf ~` is denied.\n' >"$T/one.md"
  printf 'rm -rf ~\tmain\tdeny\trm-protected\tspec:1\n' >"$T/one.tsv"
  : >"$T/none"
  printf '[commit]\n\tgpgsign = true\n[gpg]\n\tprogram = /usr/bin/false\n\tformat = openpgp\n' >"$T/gitconfig"
  stub deny deny
  GIT_CONFIG_GLOBAL=$T/gitconfig LANE_SAFETY=$T/deny run "$LINT" --doc "$T/one.md" --corpus "$T/one.tsv" --fragments "$T/none" --known "$T/none" -j 1
  echo "$output"
  [ "$status" -eq 0 ]
}

@test "a rule id ending in @casefold is judged with WAAAGH_LANE_CASEFOLD=yes, the others with no" {
  printf '`rm -r ~/.GRADLE` is denied.\n' >"$T/one.md"
  printf '#!/bin/sh\ncat >/dev/null\nif [ "$WAAAGH_LANE_CASEFOLD" = yes ]; then printf %%s "{\\"hookSpecificOutput\\":{\\"permissionDecision\\":\\"deny\\"}}"; fi\n' >"$T/fold"
  chmod +x "$T/fold"
  : >"$T/none"
  printf 'rm -r ~/.GRADLE\tmain\tdeny\tcasefold@casefold\tspec:1\n' >"$T/one.tsv"
  LANE_SAFETY=$T/fold run "$LINT" --doc "$T/one.md" --corpus "$T/one.tsv" --fragments "$T/none" --known "$T/none" -j 1
  [ "$status" -eq 0 ]
  printf 'rm -r ~/.GRADLE\tmain\tdeny\tcasefold\tspec:1\n' >"$T/one.tsv"
  LANE_SAFETY=$T/fold run "$LINT" --doc "$T/one.md" --corpus "$T/one.tsv" --fragments "$T/none" --known "$T/none" -j 1
  [ "$status" -eq 1 ]
  [[ "$output" == *"doc says deny, the hook says allow [casefold]"* ]]
}

@test "a fragment on one doc line does not exempt the same text as an example on another" {
  printf 'First `xargs rm` asks.\nThen `xargs rm` is a fragment.\n' >"$T/one.md"
  printf 'xargs rm\tmain\task\txargs-rm\tspec:1\n' >"$T/one.tsv"
  printf '@2 xargs rm\n' >"$T/frags2"
  lint_one() { run "$LINT" --doc "$T/one.md" --corpus "$T/one.tsv" --fragments "$T/frags2" --known "$T/frags2" --no-judge; }
  lint_one
  [ "$status" -eq 0 ]
  printf '# no rows\n' >"$T/one.tsv"
  lint_one
  [ "$status" -eq 1 ]
  [[ "$output" == *'spec:1: no corpus row for the example `xargs rm`'* ]]
  [[ "$output" != *'spec:2:'* ]]
  printf 'xargs rm\n' >"$T/frags2"
  lint_one
  [ "$status" -eq 0 ]
}

@test "--fix-lines on the real contract after an inserted line: 0 findings, xargs rm -r stays off the xargs rm line, @ fragments move" {
  D=$ROOT/skills/orchestrate/lane-safety.md
  C=$ROOT/testdata/lane-safety
  cp "$D" "$T/real.md"
  cp "$C/corpus.tsv" "$T/real.tsv"
  cp "$C/spec-fragments.txt" "$T/real-frags"
  sed -i.bak '10a\
A new line.' "$T/real.md"
  run "$LINT" --doc "$T/real.md" --corpus "$T/real.tsv" --fragments "$T/real-frags" --known "$C/spec-known.tsv" --no-judge
  [ "$status" -eq 1 ]
  run "$LINT" --doc "$T/real.md" --corpus "$T/real.tsv" --fragments "$T/real-frags" --known "$C/spec-known.tsv" --fix-lines --no-judge
  [ "$status" -eq 0 ]
  [[ "$output" == *"1 fragments"* ]]
  run "$LINT" --doc "$T/real.md" --corpus "$T/real.tsv" --fragments "$T/real-frags" --known "$C/spec-known.tsv" --no-judge
  [ "$status" -eq 0 ]
  [[ "$output" == *"0 findings"* ]]
  # every line of the doc moved by one: each row's source and each @ fragment, the pair included
  r=$(awk -F'\t' '$1 == "xargs rm -r" && $2 == "lane" { sub(/spec:/, "", $5); print $5 }' "$C/corpus.tsv")
  x=$(awk -F'\t' '$1 == "xargs rm" && $2 == "lane" { sub(/spec:/, "", $5); print $5 }' "$C/corpus.tsv")
  f=$(awk '/^@[0-9]+ xargs rm$/ { sub(/^@/, ""); print $1 }' "$C/spec-fragments.txt")
  grep -q $'^xargs rm -r\tlane\tdeny\txargs-rm-r\tspec:'$((r + 1))'$' "$T/real.tsv"
  grep -q $'^xargs rm\tlane\tdeny\txargs-rm\tspec:'$((x + 1))'$' "$T/real.tsv"
  grep -q "^@$((f + 1)) xargs rm\$" "$T/real-frags"
}

@test "a fenced block is a snippet: no span of it needs a row, and the line count goes on after it" {
  printf 'Intro `rm -rf ~` is denied.\n```sh\nawk -F x y | sort\n```\nAfter `rm -rf ../x` is denied.\n~~~\n`kill 1 2`\n~~~\n' >"$T/fence.md"
  printf 'rm -rf ~\tmain\tdeny\trm\tspec:1\nrm -rf ../x\tlane\tdeny\trm\tspec:5\n' >"$T/fence.tsv"
  run "$LINT" --doc "$T/fence.md" --corpus "$T/fence.tsv" --fragments "$T/frags" --known "$T/known.tsv" --no-judge
  [ "$status" -eq 0 ]
  run "$LINT" --doc "$T/fence.md" --list
  [ "$status" -eq 0 ]
  [[ "$output" == *$'5\trm -rf ../x'* ]]
  [[ "$output" != *awk* ]]
  [[ "$output" != *'kill 1'* ]]
}

@test "a fence with no closing line is a finding naming its line, not a silent end of the examples" {
  printf 'Intro `rm -rf ~` is denied.\n```sh\nawk -F x y | sort\nAfter `rm -rf ../x` is denied.\n' >"$T/fence.md"
  printf 'rm -rf ~\tmain\tdeny\trm\tspec:1\n' >"$T/fence.tsv"
  run "$LINT" --doc "$T/fence.md" --corpus "$T/fence.tsv" --fragments "$T/frags" --known "$T/known.tsv" --no-judge
  [ "$status" -eq 1 ]
  [[ "$output" == *'spec:2: a fence (```) with no closing line: every example after it is skipped'* ]]
  [[ "$output" == *"1 findings"* ]]
  printf '~~~~\n' >"$T/fence.md"
  run "$LINT" --doc "$T/fence.md" --corpus "$T/fence.tsv" --fragments "$T/frags" --known "$T/known.tsv" --no-judge
  [ "$status" -eq 1 ]
  [[ "$output" == *'spec:1: a fence (~~~~) with no closing line'* ]]
}

@test "--fix-lines on the real contract: deleting any example line leaves a finding, a copy elsewhere is no anchor" {
  D=$ROOT/skills/orchestrate/lane-safety.md
  C=$ROOT/testdata/lane-safety
  silent=""
  # --fix-lines moves the rows, then lints: exit 1 is a finding.
  for l in $(awk -F'\t' '$5 ~ /^spec:[0-9]+$/ { sub(/^spec:/, "", $5); print $5 }' "$C/corpus.tsv" | sort -un); do
    sed "${l}d" "$D" >"$T/real.md"
    cp "$C/corpus.tsv" "$T/real.tsv"
    cp "$C/spec-fragments.txt" "$T/real-frags"
    rc=0
    "$LINT" --doc "$T/real.md" --corpus "$T/real.tsv" --fragments "$T/real-frags" --known "$C/spec-known.tsv" --fix-lines --no-judge >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 1 ] || silent="$silent $l(rc $rc)"
  done
  echo "deletions with no finding:$silent"
  [ -z "$silent" ]
  # The xargs rm -r line: its rows stay, not on the xargs rm line above it, nor on the
  # /usr/bin/xargs rm -rf copy further down.
  r=$(awk -F'\t' '$1 == "xargs rm -r" && $2 == "lane" { print $5 }' "$C/corpus.tsv")
  sed "${r#spec:}d" "$D" >"$T/real.md"
  cp "$C/corpus.tsv" "$T/real.tsv"
  cp "$C/spec-fragments.txt" "$T/real-frags"
  run "$LINT" --doc "$T/real.md" --corpus "$T/real.tsv" --fragments "$T/real-frags" --known "$C/spec-known.tsv" --fix-lines --no-judge
  [ "$status" -eq 1 ]
  [[ "$output" == *"spec:${r#spec:} left in place"* ]]
  [ "$(grep -c $'\txargs-rm-r\t'"$r"'$' "$T/real.tsv")" -eq 3 ]
}

@test "--fix-lines follows a block moved down to its own new line, not to a copy of its span nearer by" {
  D=$ROOT/skills/orchestrate/lane-safety.md
  C=$ROOT/testdata/lane-safety
  r=$(awk -F'\t' '$1 == "xargs rm -r" && $2 == "lane" { sub(/spec:/, "", $5); print $5 }' "$C/corpus.tsv")
  # Move the three lines around the xargs rm -r example 36 lines down.
  sed -n "1,$((r - 2))p" "$D" >"$T/real.md"
  sed -n "$((r + 2)),$((r + 37))p" "$D" >>"$T/real.md"
  sed -n "$((r - 1)),$((r + 1))p" "$D" >>"$T/real.md"
  sed -n "$((r + 38)),\$p" "$D" >>"$T/real.md"
  cp "$C/corpus.tsv" "$T/real.tsv"
  cp "$C/spec-fragments.txt" "$T/real-frags"
  run "$LINT" --doc "$T/real.md" --corpus "$T/real.tsv" --fragments "$T/real-frags" --known "$C/spec-known.tsv" --fix-lines --no-judge
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"0 rows left in place"* ]]
  grep -q $'^/usr/bin/xargs rm -rf\tmain\tdeny\txargs-rm-r\tspec:'$((r + 36))'$' "$T/real.tsv"
}

@test "a part span that is one row's quoted script is no other row's own span: deleting the longer script's example is a finding (#749)" {
  printf 'Refused: `echo "== {} =="; find src/{} -type f -exec grep -l x {} +`; allowed: `find src/{} -type f`.\n' >"$T/part.md"
  {
    printf "xargs -I{} sh -c 'echo \"== {} ==\"; find src/{} -type f -exec grep -l x {} +'\tlane\tdeny\txargs-sh-scan\tspec:1\n"
    printf "xargs -I{} sh -c 'find src/{} -type f'\tlane\tallow\txargs-sh-scan\tspec:1\n"
  } >"$T/part.tsv"
  run "$LINT" --doc "$T/part.md" --corpus "$T/part.tsv" --fragments "$T/frags" --known "$T/known.tsv" --no-judge
  [ "$status" -eq 0 ]
  printf 'Refused: nothing; allowed: `find src/{} -type f`.\n' >"$T/part.md"
  run "$LINT" --doc "$T/part.md" --corpus "$T/part.tsv" --fragments "$T/frags" --known "$T/known.tsv" --no-judge
  [ "$status" -eq 1 ]
  [[ "$output" == *'corpus.tsv:1: spec:1 holds no span of the row`s command `xargs -I{} sh -c '\''echo "== {} =="; find src/{} -type f -exec grep -l x {} +'\''` (the example is gone from the doc)'* ]]
  [[ "$output" != *'corpus.tsv:2:'* ]]
}

@test "the real contract: deleting the span row 121's own example is on leaves a finding, the shorter script beside it is no anchor (#749)" {
  D=$ROOT/skills/orchestrate/lane-safety.md
  C=$ROOT/testdata/lane-safety
  span='`echo "== {} =="; find src/{} -type f -exec grep -l x {} +`'
  l=$(S="$span" awk 'index($0, ENVIRON["S"]) { print NR; exit }' "$D")
  [ -n "$l" ]
  S="$span" perl -pe 's/\Q$ENV{S}\E//' "$D" >"$T/real.md"
  run "$LINT" --doc "$T/real.md" --corpus "$C/corpus.tsv" --fragments "$C/spec-fragments.txt" --known "$C/spec-known.tsv" --no-judge
  [ "$status" -eq 1 ]
  [[ "$output" == *"spec:$l holds no span of the row\`s command \`xargs -I{} sh -c 'echo \"== {} ==\"; find src/{} -type f -exec grep -l x {} +'\`"* ]]
  [[ "$output" == *"1 findings"* ]]
}

@test "--fix-lines: deleting one of two adjacent lines holding the same example is a finding, not a merge (#749)" {
  printf '`rm -rf ~`\n`rm -rf ~`\n`rm -rf /x`\n`rm -rf /y`\n' >"$T/dup.md"
  {
    printf 'rm -rf ~\tlane\tdeny\trm\tspec:1\n'
    printf 'rm -rf ~\tmain\tdeny\trm\tspec:2\n'
    printf 'rm -rf /x\tlane\tdeny\trm\tspec:3\n'
    printf 'rm -rf /y\tlane\tdeny\trm\tspec:4\n'
  } >"$T/dup.tsv"
  dup() { run "$LINT" --doc "$T/dup.md" --corpus "$T/dup.tsv" --fragments "$T/frags" --known "$T/known.tsv" --no-judge "$@"; }
  dup
  [ "$status" -eq 0 ]
  sed -i.bak '1d' "$T/dup.md"
  dup --fix-lines
  echo "$output"
  [ "$status" -eq 1 ]
  [[ "$output" == *'corpus.tsv:2: spec:2 left in place: line 1 holds `rm -rf ~` for spec:1 too'* ]]
  [[ "$output" == *'corpus.tsv:2: spec:2 holds no span'* ]]
  grep -q $'^rm -rf /x\tlane\tdeny\trm\tspec:2$' "$T/dup.tsv"
  grep -q $'^rm -rf /y\tlane\tdeny\trm\tspec:3$' "$T/dup.tsv"
}

@test "--fix-lines: a row with inserted lines on both sides of it is reported, not moved (#749)" {
  {
    printf 'rm -rf /a\tlane\tdeny\trm\tspec:1\n'
    printf 'rm -rf /b\tlane\tdeny\trm\tspec:2\n'
    printf 'rm -rf /c\tlane\tdeny\trm\tspec:3\n'
    printf 'rm -rf /d\tlane\tdeny\trm\tspec:4\n'
  } >"$T/both.tsv"
  # The doc was /a /b /c /d, one per line: a line went in above /b and one below it.
  printf '`rm -rf /a`\nA new line.\n`rm -rf /b`\nA new line.\n`rm -rf /c`\n`rm -rf /d`\n' >"$T/both.md"
  run "$LINT" --doc "$T/both.md" --corpus "$T/both.tsv" --fragments "$T/frags" --known "$T/known.tsv" --no-judge --fix-lines
  echo "$output"
  [ "$status" -eq 1 ]
  [[ "$output" == *'corpus.tsv:2: spec:2 left in place: no line where the doc around it moved holds `rm -rf /b`'* ]]
  [[ "$output" == *'corpus.tsv:2: spec:2 holds no span of the row`s command `rm -rf /b` (it is on line 3 now'* ]]
  grep -q $'^rm -rf /c\tlane\tdeny\trm\tspec:5$' "$T/both.tsv"
}
