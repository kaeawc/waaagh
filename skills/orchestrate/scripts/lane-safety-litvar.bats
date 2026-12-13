#!/usr/bin/env bats
# lane-safety.sh: a variable assigned a literal (NAME=/abs, NAME=~/x) at the top level and never
# reassigned is expanded, also when a ( or its name sits in data (a single-quoted string, a quoted
# heredoc body, a comment or a -X option word given to a plain command), when the value is followed
# by .new, and when the assignment starts a list after a closed one (`a && b; NAME=/abs`). Each case
# is reduced from a command that got a false ask. The pins below must still ask: the value is
# unknowable there, or something may set NAME in this shell.
# Run: bats lane-safety-litvar.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  T=$BATS_TEST_TMPDIR
  export HOME="$T/home" WAAAGH_LANE_TEMP="$T/scratch" ORCHESTRATE_STATE_DIR="$T/state"
  unset CDPATH ANDROID_HOME ANDROID_SDK_ROOT WAAAGH_LANE_ROOT WAAAGH_LANE_ALLOW WAAAGH_PROTECTED_PATHS WAAAGH_LANE_SAFETY ANDROID_SERIAL TMPDIR
  mkdir -p "$HOME/Library" "$T/scratch" "$T/main"
  git -C "$T/main" init -q
  git -C "$T/main" commit -q --allow-empty -m init
  git -C "$T/main" worktree add -q "$T/lane" -b lane
  # No lanes.tsv row: the owner's own session, where a path built from a variable asks.
  LANE="$T/lane"
  FAILS=""
}

payload() { jq -cn --arg c "$1" --arg d "$2" '{tool_name: "Bash", tool_input: {command: $c}, cwd: $d}'; }

# expect VERDICT CMD [REASON]: CMD run in $LANE; mismatches collect in $FAILS (done_ reports them).
expect() {
  local want=$1 cmd=$2 why=${3:-} out rc=0 got
  out=$("$SCRIPTS/lane-safety.sh" <<<"$(payload "$cmd" "$LANE")") || rc=$?
  if ((rc != 0)); then FAILS="$FAILS
[$cmd] exit $rc"; return 0; fi
  got=allow
  [ -z "$out" ] || got=$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")
  if [ "$got" != "$want" ]; then FAILS="$FAILS
[$cmd]: want $want, got $got $out"
  elif [ -n "$why" ] && [[ "$out" != *"$why"* ]]; then FAILS="$FAILS
[$cmd]: reason lacks '$why': $out"; fi
}
done_() { [ -z "$FAILS" ] || { echo "mismatches:$FAILS"; return 1; }; }

@test "a ( in single quotes, a quoted heredoc body or a comment leaves the prefix straight" {
  # printf 'a (docs) b' (#51 in the corpus: the review ledger run as $L).
  expect allow "L=$LANE/l.sh; printf 'a (docs) b'; \$L record"
  # python3 - <<'PY' ... print(open('a')) ... PY, then mv \$F.new \$F.
  expect allow "F=$LANE/f; python3 - <<'PY'
print(open('a'))
PY
mv \$F.new \$F"
  expect allow "# a (comment)
L=$LANE/l.sh; \$L record"
  # The value is still judged: a ( in quotes no longer hides a protected path.
  expect deny "L=\$HOME; printf 'a (docs) b'; rm -rf \$L" "protected path $HOME"
  done_
}

@test "a ( the shell reads after the assignment does not undo it" {
  expect allow "SP=$LANE/sp; rm -rf \$SP/trace; ( true )"
  expect allow "LS=$LANE/ls.sh; j() { \$LS x; }; j"
  done_
}

@test "NAME in single quotes, a quoted heredoc body or a -X option of a plain command is no use of NAME" {
  expect allow "L=$LANE/l.sh; printf 'not in METHODS L'; \$L record"
  expect allow "F=$LANE/f; python3 - <<'PY'
print(F, open(p).read())
PY
mv \$F.new \$F"
  # gh run download -D \$D, git -C \$C.
  expect allow "D=$LANE/cov; rm -rf \$D; gh run download 1 -D \$D"
  expect allow "C=$LANE/chk; rm -rf \$C; git -C $LANE status"
  done_
}

@test "\$NAME.new expands as \$NAME/x does" {
  expect allow "F=$LANE/f.tsv; sort \$F >\$F.new && mv \$F.new \$F"
  expect deny "F=\$HOME/Library; mv x \$F.new; rm -rf \$F" "protected path $HOME/Library"
  done_
}

@test "an assignment that starts a list after a closed one is recorded" {
  expect allow "cd $LANE && ls; D=$LANE/d; rm -rf \$D"
  expect allow "echo x | cat; L=$LANE/l.sh; \$L record"
  expect allow "for n in 1 2; do echo \$n; done; D=$LANE/d; rm -rf \$D"
  expect deny "cd $LANE && ls; D=\$HOME; rm -rf \$D" "protected path $HOME"
  done_
}

@test "pins: an unknowable value still asks" {
  expect ask "L=\$(echo $LANE/x); rm -rf \$L" "path built from a variable"
  expect ask "for d in $LANE/a $LANE/b; do rm -rf \$d; done" "path built from a variable"
  expect ask "L=$LANE/x; rm -rf \$L; L=/tmp/y" "path built from a variable"
  expect ask "L=$LANE/x; read L; rm -rf \$L" "path built from a variable"
  # Conditional, piped, looped or relative to a cwd the hook cannot be sure of.
  expect ask "true && L=$LANE/x; rm -rf \$L" "path built from a variable"
  expect ask "true |
L=$LANE/x; rm -rf \$L" "path built from a variable"
  expect ask "for i in a; do L=$LANE/x; done; rm -rf \$L" "path built from a variable"
  expect ask "cd /nonexistent && ls; L=x; rm -rf \$L" "path built from a variable"
  expect ask "repeat 0 do
L=$LANE/x
done; rm -rf \$L" "path built from a variable"
  done_
}

@test "pins: anything that may set NAME in this shell keeps it unknowable" {
  expect ask "L=$LANE/x; eval 'L=/'; rm -rf \$L" "path built from a variable"
  expect ask "L=$LANE/x; trap 'L=/' EXIT; rm -rf \$L" "path built from a variable"
  expect ask "L=$LANE/x; declare 'L=/'; rm -rf \$L" "path built from a variable"
  expect ask "L=$LANE/x; printf -v L /; rm -rf \$L" "path built from a variable"
  # Data that may become a name or an arithmetic assignment: an assignment's value, a function's
  # argument, zsh printf %d, a sourced heredoc, \$_.
  expect ask "L=$LANE/x; n='L'; rm -rf \$L" "path built from a variable"
  expect ask "L=$LANE/x; f() { :; }; f 'L'; rm -rf \$L" "path built from a variable"
  expect ask "L=$LANE/x; printf '%d' 'L=5'; rm -rf \$L" "path built from a variable"
  expect ask "L=$LANE/x; printf '%d' 'L'; rm -rf \$L" "path built from a variable"
  expect ask "L=$LANE/x; . /dev/stdin <<'EOF'
L=/
EOF
rm -rf \$L" "path built from a variable"
  expect ask "L=$LANE/x; echo 'L'; x=\$_; rm -rf \$L" "path built from a variable"
  done_
}

@test "pins: a child shell's script is code" {
  # The reassignment in bash -c runs rm -rf \$L itself.
  expect ask "L=$LANE/x; bash -c 'L=/; rm -rf \$L'"
  # A quoted heredoc fed to bash or sh is a script: NAME set in it counts.
  expect ask "L=$LANE/x; bash <<'EOF'
L=/
rm -rf \$L
EOF"
  expect ask "L=$LANE/x; sh <<'EOF'
L=/
EOF
rm -rf \$L" "path built from a variable"
  expect ask "L=$LANE/x; env sh -c 'L=/'; rm -rf \$L" "path built from a variable"
  done_
}

@test "pins: a builtin that reads a variable name back from data keeps NAME unknowable (review P1)" {
  local n="$LANE/n"
  expect ask "L=$LANE/x; echo 'L' >$n; export \"\$(<$n)=/\"; rm -rf \$L" "path built from a variable"
  expect ask "L=$LANE/x; echo 'L' >$n; typeset \$(cat $n)=/; rm -rf \$L" "path built from a variable"
  expect ask "L=$LANE/x; echo 'L' >$n; declare \$(cat $n)=/; rm -rf \$L" "path built from a variable"
  expect ask "L=$LANE/x; echo 'L' >$n; readonly \$(cat $n)=/; rm -rf \$L" "path built from a variable"
  expect ask "L=$LANE/x; echo 'L' >$n; unset \$(cat $n); rm -rf \$L/y" "path built from a variable"
  expect ask "L=$LANE/x; printf '%s=/' 'L' >$n; export \$(cat $n); rm -rf \$L" "path built from a variable"
  expect ask "L=$LANE/x; echo 'L' >$n; N=\$(cat $n); export \$N=/; rm -rf \$L" "path built from a variable"
  expect ask "L=$LANE/x; echo 'L' >$n; N=\$(cat $n); : \$((\$N = 5)); rm -rf \$L" "path built from a variable"
  done_
}

@test "pins: a heredoc the hook may misread gives no data spans (#644)" {
  # A delimiter escaped mid-word: the shell's delimiter is `E F`, so `read L` runs.
  expect ask "L=$LANE/x; cat <<E\\ F
E F
read L <<< /
E
rm -rf \$L" "path built from a variable"
  # A heredoc inside \$(...) whose body holds a ).
  expect ask "L=$LANE/x; echo \$(cat <<'EOF'
) '
EOF
); read L <<< /; echo \\'; rm -rf \$L" "path built from a variable"
  done_
}

@test "pins: a command word outside the allowlist, or arithmetic on an expansion, keeps NAME unknowable (re-review)" {
  local n="$LANE/n" p
  # zsh builtins that set the variable named by their argument.
  expect ask "L=$LANE/x; echo 'L' >$n; set -A \$(<$n) /; rm -rf \$L" "path built from a variable"
  expect ask "L=$LANE/x; echo 'L' >$n; zstyle :x y /; zstyle -s :x y \$(<$n); rm -rf \$L" "path built from a variable"
  expect ask "L=$LANE/x; echo 'L' >$n; zformat -f \$(<$n) /; rm -rf \$L" "path built from a variable"
  # N holds L=0, built from two data pieces: arithmetic on it assigns L.
  p="printf '%s' 'L' >$n; printf '%s' '=0' >>$n; N=\$(<$n)"
  expect ask "L=$LANE/x; $p; [[ 1 -eq \$N ]]; rm -rf \$L" "path built from a variable"
  expect ask "L=$LANE/x; $p; echo \${X[\$N]}; rm -rf \$L" "path built from a variable"
  expect ask "L=$LANE/x; $p; echo \${X:\$N}; rm -rf \$L" "path built from a variable"
  expect ask "L=$LANE/x; $p; echo \$[\$N]; rm -rf \$L" "path built from a variable"
  # An unknown, quoted or wrapped command word.
  expect ask "L=$LANE/x; nice echo 'L'; rm -rf \$L" "path built from a variable"
  expect ask "L=$LANE/x; e''cho 'L'; rm -rf \$L" "path built from a variable"
  done_
}

@test "a setter whose name word the hook cannot spell out keeps every variable unknowable (#637)" {
  # The repro: L may be set by a name the hook cannot read.
  expect ask "n=\$(printf '\\x4c'); declare \"\$n=/\"; rm -rf \$L" "names a variable the hook cannot read"
  local s
  for s in 'declare "$n=/"' 'typeset "$n=/"' 'export "$n=/"' 'local "$n=/"' 'readonly "$n=/"' \
    'declare -- "$n"=/' 'declare ${n}=/' 'printf -v "$n" /' 'print -v "$n" /' 'read "$n" <<</' \
    'mapfile "$n" <<</' 'readarray -t "$n" <<</' 'getopts a "$n"' 'unset "$n"' 'let "$n=0"' \
    'declare -n r="$n"; r=/' ': ${!n:=/}'; do
    expect ask "L=$LANE/x; $s; rm -rf \$L" "names a variable the hook cannot read"
    # Order does not save it: a loop runs the setter before the next deletion.
    expect ask "L=$LANE/x; for i in 1 2; do rm -rf \$L; $s; done"
  done
  # HOME, PWD and TMPDIR may move too: a deletion through them asks.
  expect ask "n=\$(printf '\\x48OME'); declare \"\$n=/\"; rm -rf ~/x" "names a variable the hook cannot read"
  expect ask "declare \"\$n=/\"; rm -rf \$PWD/x"
  # A literal path is still judged as written.
  expect allow "L=$LANE/x; declare \"\$n=/\"; rm -rf $LANE/y"
  done_
}

@test "arithmetic that may set a name read from data keeps every variable unknowable (#637)" {
  local s
  for s in "printf '%d' \$N" "print -f '%d' \$N" "printf \"\$f\" \$N" '[[ -v X[$N] ]]' '[[ $N -eq 1 ]]' \
    'echo $((N))' 'echo $[N]'; do
    expect ask "L=$LANE/x; $s; rm -rf \$L"
  done
  done_
}

@test "names the shell sets itself are never recorded; plain setters still expand (#637)" {
  expect ask "R=$LANE/x; RANDOM=$LANE/x; rm -rf \$RANDOM"
  expect ask "SECONDS=$LANE/x; rm -rf \$SECONDS"
  expect ask "_=$LANE/x; rm -rf \$_"
  # Setters whose names the hook reads, and expansions that name no variable, leave L known.
  expect allow "L=$LANE/x; printf '%s\\n' \"\$x\"; rm -rf \$L"
  expect allow "L=$LANE/x; read -r line <<<\"\$x\"; rm -rf \$L"
  expect allow "L=$LANE/x; export PATH=\"\$PATH:/y\"; rm -rf \$L"
  expect allow "L=$LANE/x; printf -v y '%s' \"\$x\"; rm -rf \$L"
  done_
}
