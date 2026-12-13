#!/usr/bin/env bats
# dev/lane-safety-ast-diff.sh (#641): lane-safety.sh's tokenizer cross-checked against shfmt's AST.
# The dump (WAAAGH_LANE_SAFETY_DUMP=tokens) is checked without shfmt; the cross-check needs it: CI
# pins it (test.yml, SHFMT and SHFMT_REQUIRED=1), and locally a missing shfmt skips those tests.
# Over testdata/lane-safety/ast-cases.tsv the hook must agree with shfmt, and the hook from before
# #646 (cd46b4f) must show both of its false asks: a ( and the variable's name in quoted text.
# Run: bats dev-lane-safety-ast-diff.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  ROOT="$(cd "$SCRIPTS/../../.." && pwd)"
  DIFF=$ROOT/dev/lane-safety-ast-diff.sh
  HOOK=$SCRIPTS/lane-safety.sh
  T=$BATS_TEST_TMPDIR
  PRE646=cd46b4f00d79792c87438f6e34d67f69c70c5ee0
  export HOME="$T/home"
  unset WAAAGH_LANE_ROOT WAAAGH_LANE_SAFETY WAAAGH_LANE_SAFETY_DUMP
  mkdir -p "$HOME" "$T/cwd"
}

need_shfmt() {
  command -v "${SHFMT:-shfmt}" >/dev/null 2>&1 && return 0
  [ "${SHFMT_REQUIRED:-}" != 1 ] || { echo "SHFMT_REQUIRED=1 but no shfmt (SHFMT=${SHFMT:-})"; false; }
  skip "shfmt not found (optional locally; CI pins it)"
}

dump() {
  jq -cn --arg c "$1" --arg d "$T/cwd" '{tool_name: "Bash", tool_input: {command: $c}, cwd: $d}' |
    WAAAGH_LANE_SAFETY_DUMP=tokens "$HOOK"
}

@test "dump: words with their roles, expansion and quoting, substitutions and literal variables" {
  run dump "X=/tmp/x; echo 'a (b)' \"\$X\" 2>/dev/null \"\$(ls -1)\" e\\ f"
  [ "$status" -eq 0 ]
  expected=$(printf '%s\n' \
    $'w\t1\tasg\t0\t0\tX=/tmp/x' \
    $'w\t2\tcmd\t0\t0\techo' \
    $'w\t2\targ\t0\t1\ta (b)' \
    $'w\t2\targ\t1\t1\t$X' \
    $'w\t2\tredir\t0\t0\t2>' \
    $'w\t2\trword\t0\t0\t/dev/null' \
    $'w\t2\targ\t1\t1\t$(...)' \
    $'w\t2\targ\t0\t1\te f' \
    $'s\t1' \
    $'w\t3\tcmd\t0\t0\tls' \
    $'w\t3\targ\t0\t0\t-1' \
    $'v\tX\tyes\t1')
  [ "$output" = "$expected" ]
}

@test "dump: a ( the shell reads, and a name the hook cannot expand" {
  run dump 'X=/tmp/x; (cd /tmp); read X'
  [ "$status" -eq 0 ]
  [[ "$output" == *$'p\t('* && "$output" == *$'p\t)'* ]]
  [[ "$output" == *$'v\tX\tyes\t2'* ]]
}

@test "dump off: the hook decides as before" {
  run bash -c 'jq -cn --arg c "rm -rf ~" --arg d "$1" "{tool_name: \"Bash\", tool_input: {command: \$c}, cwd: \$d}" | "$2"' _ "$T/cwd" "$HOOK"
  [ "$status" -eq 0 ]
  [[ "$output" == *permissionDecision* && "$output" != *$'w\t'* ]]
}

@test "no shfmt: skipped with a notice, exit 3" {
  run env SHFMT="$T/no-shfmt" "$DIFF"
  [ "$status" -eq 3 ]
  [[ "$output" == *"shfmt not found"* ]]
}

@test "usage: --hook and --rev together, an unknown flag, a missing file" {
  run "$DIFF" --hook "$HOOK" --rev HEAD
  [ "$status" -eq 2 ]
  run "$DIFF" --bogus
  [ "$status" -eq 2 ]
  run env SHFMT=true "$DIFF" "$T/missing.tsv"
  [ "$status" -eq 2 ]
}

# A stand-in shfmt prints shfmt's JSON (typedjson: zero fields left out) for one command, so the
# comparison itself is checked without shfmt: `X=/a; echo 'X (b)' "$X" 2>/dev/null`.
fake_shfmt() {
  local p
  p() { printf '{"Offset":%d,"Line":1,"Col":%d}' "$1" $(($1 + 1)); }
  {
    printf '{"Type":"File","Pos":%s,"End":%s,"Stmts":[' "$(p 0)" "$(p 35)"
    printf '{"Pos":%s,"End":%s,"Position":%s,"Cmd":{"Type":"CallExpr","Pos":%s,"End":%s,"Assigns":[{"Pos":%s,"End":%s,"Name":{"Value":"X"},"Value":{"Pos":%s,"End":%s,"Parts":[{"Type":"Lit","Pos":%s,"End":%s,"Value":"/a"}]}}]}},' \
      "$(p 0)" "$(p 4)" "$(p 0)" "$(p 0)" "$(p 4)" "$(p 0)" "$(p 4)" "$(p 2)" "$(p 4)" "$(p 2)" "$(p 4)"
    printf '{"Pos":%s,"End":%s,"Position":%s,"Cmd":{"Type":"CallExpr","Pos":%s,"End":%s,"Args":[' "$(p 6)" "$(p 35)" "$(p 6)" "$(p 6)" "$(p 23)"
    printf '{"Pos":%s,"End":%s,"Parts":[{"Type":"Lit","Pos":%s,"End":%s,"Value":"echo"}]},' "$(p 6)" "$(p 10)" "$(p 6)" "$(p 10)"
    printf '{"Pos":%s,"End":%s,"Parts":[{"Type":"SglQuoted","Pos":%s,"End":%s,"Value":"X (b)"}]},' "$(p 11)" "$(p 18)" "$(p 11)" "$(p 18)"
    printf '{"Pos":%s,"End":%s,"Parts":[{"Type":"DblQuoted","Pos":%s,"End":%s,"Parts":[{"Type":"ParamExp","Pos":%s,"End":%s,"Short":true,"Param":{"Value":"X"}}]}]}]},' \
      "$(p 19)" "$(p 23)" "$(p 19)" "$(p 23)" "$(p 20)" "$(p 22)"
    printf '"Redirs":[{"Pos":%s,"End":%s,"OpPos":%s,"Op":54,"N":{"Value":"2"},"Word":{"Pos":%s,"End":%s,"Parts":[{"Type":"Lit","Pos":%s,"End":%s,"Value":"/dev/null"}]}}]}]}\n' \
      "$(p 24)" "$(p 35)" "$(p 25)" "$(p 26)" "$(p 35)" "$(p 26)" "$(p 35)"
  } >"$T/ast.json"
  printf '#!/bin/sh\ncat >/dev/null\ncat "%s"\n' "$T/ast.json" >"$T/shfmt"
  chmod +x "$T/shfmt"
  printf '%s\n' "X=/a; echo 'X (b)' \"\$X\" 2>/dev/null" >"$T/cases.tsv"
}

@test "stand-in shfmt: the hook agrees" {
  fake_shfmt
  run "$DIFF" --shfmt "$T/shfmt" "$T/cases.tsv"
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"1 compared, 0 findings"* ]]
}

@test "stand-in shfmt: a hook that splits a word differently is a words finding" {
  fake_shfmt
  sed 's/"Value":"X (b)"/"Value":"X(b)"/' "$T/ast.json" >"$T/ast2.json" && mv "$T/ast2.json" "$T/ast.json"
  run "$DIFF" --shfmt "$T/shfmt" "$T/cases.tsv"
  echo "$output"
  [ "$status" -eq 1 ]
  [[ "$output" == *$'\twords\t'*"shfmt:"*"X(b)"*"hook:"*"X (b)"* ]]
}

@test "stand-in shfmt: the hook from before #646 shows its false ask" {
  git -C "$ROOT" cat-file -e "$PRE646^{commit}" 2>/dev/null || skip "$PRE646 is not in this clone"
  fake_shfmt
  run "$DIFF" --shfmt "$T/shfmt" --rev "$PRE646" "$T/cases.tsv"
  echo "$output"
  [ "$status" -eq 1 ]
  [[ "$output" == *$'\tvars\t'*"a false ask"*"recorded=no"* ]]
}

@test "shfmt: the hook agrees with shfmt on every case" {
  need_shfmt
  run "$DIFF"
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *" 0 findings"* ]]
  [[ "$output" != *" 0 compared"* ]]
}

@test "shfmt: the hook from before #646 shows both false asks (a ( and the name in quoted text)" {
  need_shfmt
  if ! git -C "$ROOT" cat-file -e "$PRE646^{commit}" 2>/dev/null; then
    [ "${SHFMT_REQUIRED:-}" != 1 ] || { echo "$PRE646 is not in this clone (CI fetches it)"; false; }
    skip "$PRE646 is not in this clone"
  fi
  grep -F "echo 'a (b)'" "$ROOT/testdata/lane-safety/ast-cases.tsv" >"$T/pre.tsv"
  grep -F "echo 'drop X here'" "$ROOT/testdata/lane-safety/ast-cases.tsv" >>"$T/pre.tsv"
  [ "$(wc -l <"$T/pre.tsv")" -eq 2 ]
  run "$DIFF" --rev "$PRE646" "$T/pre.tsv"
  echo "$output"
  [ "$status" -eq 1 ]
  [ "$(grep -c $'\tvars\t.*a false ask' <<<"$output")" -eq 2 ]
  # Today's hook expands both.
  run "$DIFF" "$T/pre.tsv"
  [ "$status" -eq 0 ]
}
