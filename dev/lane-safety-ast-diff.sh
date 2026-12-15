#!/usr/bin/env bash
# Cross-check lane-safety.sh's tokenizer against shfmt's AST (#641). For each command, the words,
# quoting, assignments and command positions the hook judged (WAAAGH_LANE_SAFETY_DUMP=tokens,
# lane-safety-dump.sh) are compared with what `shfmt --to-json` (mvdan/sh) parses, and so are the
# top-level literal assignments: the hook expands $NAME only where shfmt agrees nothing else names it.
#
# Compared, per command the AST check can follow (only simple commands in lists and pipelines, with
# their $(...) substitutions; ASCII only):
#   words  each simple command as ROLE:QUOTED:TEXT words in source order (an assignment, the command
#          word, an argument, a redirection operator and its target), as sorted multisets: a word
#          split, joined, lost or quoted differently is a finding. A paren the hook reads there is too.
#   vars   NAME=/abs at the top level, after only plain `;`/newline commands, in a command whose
#          command words are all plain (echo cat ls rm mkdir touch cp mv head tail wc sort grep true,
#          none of which reads an argument as code or a name): shfmt counts NAME outside single quotes
#          (in a word, a double-quoted string, an assignment, ${NAME op ...}), not as a whole -X option
#          word. NAME is expandable when that count is 1 (the assignment alone); the hook's v row
#          (recorded, uses 1) must agree. A false ask (#646's `(` and NAME in quoted text) and a
#          looser hook are both findings.
# Skipped, and counted: compound commands (subshells, groups, if/for/while/case, functions,
# arithmetic, [[ ]], declare/export/local, time, !, coproc), heredocs, $'...' and $"...", process
# substitution, ${...} the hook splits, extglobs, text shfmt cannot parse, and non-ASCII text.
#
# Usage: dev/lane-safety-ast-diff.sh [--hook FILE | --rev REV] [--shfmt PATH] [FILE...]
#   FILE        commands, one per line, the command in the first tab-separated column (the corpus
#               rows of #639 and dev/lane-safety-oracle.sh); # lines and a `cmd` header are skipped.
#               Default: testdata/lane-safety/corpus.tsv when it exists, and testdata/lane-safety/ast-cases.tsv
#   --hook FILE the lane-safety.sh to check (default this checkout's). One without the dump gets it:
#               a copy is run with lane-safety-dump.sh sourced after its top-level analyze
#   --rev REV   the lane-safety.sh at git revision REV, dumped the same way (cd46b4f, before #646,
#               shows the false asks #646 fixed)
#   --shfmt P   the shfmt binary (default $SHFMT, else shfmt on PATH)
# Output: one row per finding on stdout: FILE:LINE<TAB>words|vars|paren|hook<TAB>detail; a summary
# on stderr (commands compared, skipped by reason, findings).
# Exit: 0 no finding | 1 findings | 2 usage, or jq/git missing | 3 shfmt missing (notice on stderr:
# optional locally, pinned in CI)
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
me=dev/lane-safety-ast-diff.sh

usage() { echo "usage: $me [--hook FILE | --rev REV] [--shfmt PATH] [FILE...]" >&2; exit 2; }
need_val() { [[ $# -ge 2 ]] || { echo "$me: $1 needs a value" >&2; exit 2; }; }
hook="" rev="" shfmt=${SHFMT:-shfmt} files=()
while (($#)); do
  case "$1" in
    --hook) need_val "$@"; hook=$2; shift 2 ;;
    --rev) need_val "$@"; rev=$2; shift 2 ;;
    --shfmt) need_val "$@"; shfmt=$2; shift 2 ;;
    -h | --help) awk 'NR == 1 { next } /^#/ { print; next } { exit }' "$0"; exit 0 ;;
    -*) echo "$me: unknown argument: $1" >&2; usage ;;
    *) files+=("$1"); shift ;;
  esac
done
[[ -z "$hook" || -z "$rev" ]] || { echo "$me: --hook and --rev are exclusive" >&2; exit 2; }
command -v jq >/dev/null 2>&1 || { echo "$me: jq not found" >&2; exit 2; }
if ! command -v "$shfmt" >/dev/null 2>&1; then
  echo "$me: shfmt not found (SHFMT=$shfmt); skipped. Install mvdan/sh's shfmt to run the AST cross-check (CI pins it)" >&2
  exit 3
fi
if ((${#files[@]} == 0)); then
  [[ ! -f "$root/testdata/lane-safety/corpus.tsv" ]] || files+=("$root/testdata/lane-safety/corpus.tsv")
  files+=("$root/testdata/lane-safety/ast-cases.tsv")
fi
for f in "${files[@]}"; do [[ -f "$f" ]] || { echo "$me: no such file: $f" >&2; exit 2; }; done

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
dump=$root/skills/orchestrate/scripts/lane-safety-dump.sh
if [[ -n "$rev" ]]; then
  command -v git >/dev/null 2>&1 || { echo "$me: git not found" >&2; exit 2; }
  git -C "$root" show "$rev:skills/orchestrate/scripts/lane-safety.sh" >"$work/lane-safety.sh" 2>/dev/null ||
    { echo "$me: no lane-safety.sh at $rev (a shallow clone may need: git fetch --depth 1 origin $rev)" >&2; exit 2; }
  hook=$work/lane-safety.sh
fi
[[ -n "$hook" ]] || hook=$root/skills/orchestrate/scripts/lane-safety.sh
[[ -f "$hook" ]] || { echo "$me: no such hook: $hook" >&2; exit 2; }
# A hook from before the dump: a copy that sources it after its top-level analyze.
if ! grep -q WAAAGH_LANE_SAFETY_DUMP "$hook"; then
  grep -q '^  analyze "\$cmd" "\$cwd"$' "$hook" || { echo "$me: $hook has no top-level analyze to dump after" >&2; exit 2; }
  awk -v d="$dump" '{ print } $0 == "  analyze \"$cmd\" \"$cwd\"" {
    print "  if [[ \"${WAAAGH_LANE_SAFETY_DUMP:-}\" == tokens ]]; then . \"" d "\"; dump_tokens \"$cmd\"; exit 0; fi" }' \
    "$hook" >"$work/hook.sh"
  hook=$work/hook.sh
fi
mkdir -p "$work/cwd"
# Names the shell sets itself (the hook's re_special: RANDOM, PWD, MATCH, REPLY..., #637, #645) are
# never expandable, whatever shfmt counts: not compared.
special=$(sed -n "s/^re_special='\\(.*\\)'\$/\\1/p" "$hook" | head -n 1)

# The AST side: shfmt's JSON to the dump's rows (w ROLE Q TEXT per command, with a K; v NAME
# expandable count), or one "skip REASON" row. Words are rendered as the hook's tokenizer spells
# them: quotes and escapes removed, $NAME and ${...} as written, $(...) and `...` as $(...).
# shellcheck disable=SC2016 # a jq program
ast_jq='
def compound: ["Subshell","Block","IfClause","WhileClause","ForClause","CaseClause","FuncDecl",
  "ArithmCmd","TestClause","DeclClause","LetClause","TimeClause","CoprocClause","TestDecl"];
def unsupported: ["ArithmExp","ProcSubst","ExtGlob","BraceExp"];
def src($a; $b): $text | .[$a:$b];
def unq: gsub("\\\\\n"; "") | gsub("\\\\(?<c>(.|\n))"; "\(.c)");
def unqdq: gsub("\\\\\n"; "") | gsub("\\\\(?<c>[$`\"\\\\])"; "\(.c)");
def esc: gsub("\\\\"; "\\\\") | gsub("\t"; "\\t") | gsub("\n"; "\\n");
def part($dq):
  if .Type == "Lit" then (if $dq then .Value | unqdq else .Value | unq end)
  elif .Type == "SglQuoted" then (if .Dollar then error("dollar-quote") else .Value end)
  elif .Type == "DblQuoted" then (if .Dollar then error("dollar-quote") else [(.Parts // [])[] | part(true)] | add // "" end)
  elif .Type == "ParamExp" then src(.Pos.Offset; .End.Offset)
  elif .Type == "CmdSubst" then "$(...)"
  else error("unsupported-part") end;
def stmts: .. | objects | ((.Stmts? // [])[], (select(.Type == "BinaryCmd") | .X, .Y));
def word: [(.Parts // [])[] | part(false)] | add // "";
def quoted: any((.Parts // [])[]; .Type == "SglQuoted" or .Type == "DblQuoted" or (.Type == "Lit" and (.Value | test("\\\\"))));
def items($s):
  ( ($s.Cmd.Assigns // [])[] | {o: .Pos.Offset, r: "asg",
      q: (if .Value then (.Value | quoted) else false end),
      t: (.Name.Value + (if .Append then "+=" else "=" end) + (if .Value then (.Value | word) else "" end))} ),
  ( ($s.Cmd.Args // []) | to_entries[] | {o: .value.Pos.Offset, r: (if .key == 0 then "cmd" else "arg" end), q: (.value | quoted), t: (.value | word)} ),
  ( ($s.Redirs // [])[] | ({o: .OpPos.Offset, r: "redir", q: false,
      t: (((.N.Value) // "") + (src(.OpPos.Offset; .Word.Pos.Offset) | gsub("[ \t]"; "")))},
     {o: .Word.Pos.Offset, r: "rword", q: (.Word | quoted), t: (.Word | word)}) );
def namecount($n):
  ([.. | objects | (.Assigns? // [])[] | select(.Name.Value == $n)] | length)
  + ([.. | objects | select(.Type == "ParamExp" and .Param.Value == $n and
      ((.Exp != null) or (.Repl != null) or (.Slice != null) or (.Index != null) or (.Length // false) or (.Excl // false) or (.Width // false) or (.Names // null) != null))] | length)
  + ([.. | objects | select(.Type == "Lit") | .Value | select(test("^-[A-Za-z]+$") | not)
      | [match("(?<![A-Za-z0-9_$])" + $n + "(?![A-Za-z0-9_])"; "g")] | length] | add // 0);
def plaincmds: ["echo","cat","ls","rm","mkdir","touch","cp","mv","head","tail","wc","sort","grep","true"];
def vars:
  . as $f
  | if ([.. | objects | select(.Type == "CallExpr") | (.Args // [])[0] | select(. != null) | word] | all(. as $c | plaincmds | index($c))) | not
    then empty else
    reduce ($f.Stmts // [])[] as $s ({ok: true, c: []};
      if .ok | not then .
      elif ($s.Cmd.Type // "") != "CallExpr" or ($s.Background // false) or (($s.Redirs // []) | length) > 0 then .ok = false
      elif (($s.Cmd.Args // []) | length) == 0 then
        .c += [($s.Cmd.Assigns // [])[] | select((.Append // false) | not) | select(.Value != null and (.Value.Parts | length) == 1 and .Value.Parts[0].Type == "Lit" and (.Value.Parts[0].Value | test("^/[A-Za-z0-9_./-]*$"))) | .Name.Value]
      else . end)
    | .c | unique[] | . as $n | ($f | namecount($n)) as $k | "v\t\($n)\t\(if $k == 1 then "yes" else "no" end)\t\($k)"
  end;
(try [
  if ($text | explode | any(. > 127)) then "skip\tnon-ascii"
  elif ([.. | objects | select(.Type? as $t | compound | index($t))] | length) > 0 then "skip\tcompound"
  elif ([.. | objects | select(.Type? as $t | unsupported | index($t))] | length) > 0 then "skip\tunsupported"
  elif ([stmts | select((.Negated // false) or (.Coprocess // false))] | length) > 0 then "skip\tcompound"
  elif ([.. | objects | select(.Hdoc? != null)] | length) > 0 then "skip\theredoc"
  elif ([stmts | select(.Cmd == null)] | length) > 0 then "skip\tunsupported"
  elif ([.. | objects | (.Assigns? // [])[] | select(.Index != null or .Array != null or (.Naked // false))] | length) > 0 then "skip\tunsupported"
  else
    ([stmts | select(.Cmd.Type == "CallExpr")] | to_entries[]
      | .key as $k | [items(.value)] | sort_by(.o)[] | "w\t\($k)\t\(.r)\t\(if .q then 1 else 0 end)\t\(.t | esc)"),
    vars
  end
] catch ["skip\t\(. | tostring)"]) | .[]
'

found=0 compared=0 skips=""
report() { printf '%s\t%s\t%s\n' "$1" "$2" "$3"; found=$((found + 1)); }
# canon ROWS: one line per command, its words joined with " | " (a K's rows in order), sorted.
canon() { awk -F'\t' '$1 == "w" { k = $2; l[k] = (k in l ? l[k] " | " : "") $3 ":" $4 ":" $5; if (!(k in s)) { s[k] = 1; o[++n] = k } }
  END { for (i = 1; i <= n; i++) print l[o[i]] }' | LC_ALL=C sort; }

for f in "${files[@]}"; do
  n=0
  while IFS= read -r line || [[ -n "$line" ]]; do
    n=$((n + 1))
    cmd=${line%%$'\t'*}
    [[ -n "$cmd" && "$cmd" != '#'* && "$cmd" != cmd ]] || continue
    at="${f#"$root"/}:$n"
    if ! json=$("$shfmt" -ln bash --to-json <<<"$cmd" 2>/dev/null); then skips+="shfmt-error"$'\n'; continue; fi
    ast=$(jq -r --arg text "$cmd" "$ast_jq" <<<"$json")
    if [[ "$ast" == skip$'\t'* ]]; then skips+="${ast#skip$'\t'}"$'\n'; continue; fi
    got=$(jq -cn --arg c "$cmd" --arg d "$work/cwd" '{tool_name: "Bash", tool_input: {command: $c}, cwd: $d}' |
      HOME="$work/home" WAAAGH_LANE_SAFETY_DUMP=tokens bash "$hook" 2>/dev/null) || true
    if [[ "$got" != *w$'\t'* ]]; then report "$at" hook "no dump from the hook: ${got:0:200}"; continue; fi
    compared=$((compared + 1))
    # A hook that does not say what is quoted (before #646) is compared on the rest.
    if grep -q $'^w\t[^\t]*\t[^\t]*\t[^\t]*\t?\t' <<<"$got"; then
      h=$(awk -F'\t' -v OFS='\t' '$1 == "w" { print $1, $2, $3, "?", $6 }' <<<"$got" | canon)
      a=$(awk -F'\t' -v OFS='\t' '$1 == "w" { print $1, $2, $3, "?", $5 }' <<<"$ast" | canon)
    else
      h=$(awk -F'\t' -v OFS='\t' '$1 == "w" { print $1, $2, $3, $5, $6 }' <<<"$got" | canon)
      a=$(awk -F'\t' -v OFS='\t' '$1 == "w" { print $1, $2, $3, $4, $5 }' <<<"$ast" | canon)
    fi
    if [[ "$h" != "$a" ]]; then
      d=$(diff <(printf '%s\n' "$a") <(printf '%s\n' "$h") | grep '^[<>]' | sed 's/^</shfmt:/; s/^>/hook:/' | paste -sd '\t' - | sed 's/\t/  /g') || true
      report "$at" words "$cmd  =>  $d"
    fi
    if grep -q $'^p\t' <<<"$got"; then report "$at" paren "$cmd  =>  the hook reads a ( or ) that shfmt parses as no subshell, function or array"; fi
    while IFS=$'\t' read -r _ name ok k; do
      hv=$(awk -F'\t' -v n="$name" '$1 == "v" && $2 == n { print $3 "\t" $4; exit }' <<<"$got")
      hrec=${hv%%$'\t'*} huse=${hv#*$'\t'}
      [[ -z "$special" || ! "$name" =~ ^$special$ ]] || continue
      hok=no
      [[ "$hrec" != yes || "$huse" != 1 ]] || hok=yes
      [[ "$hok" == "$ok" ]] && continue
      if [[ $ok == yes ]]; then why="a false ask: shfmt finds $name only in its assignment; the hook recorded=${hrec:-no} uses=${huse:-?}"
      else why="the hook expands \$$name, but shfmt counts it $k times (read, a second assignment, \${$name op})"; fi
      report "$at" vars "$cmd  =>  $why"
    done < <(grep $'^v\t' <<<"$ast" || true)
  done <"$f"
done

{
  printf '%s: %d compared, %d findings' "$me" "$compared" "$found"
  [[ -z "$skips" ]] || printf '%s' "$skips" | sort | uniq -c | awk '{ printf ", %d skipped (%s)", $1, $2 }'
  printf '\n'
} >&2
((found == 0)) || exit 1
exit 0
