# shellcheck shell=bash
# What lane-safety.sh judged in a Bash command, for dev/lane-safety-ast-diff.sh (#641).
# Source, do not execute: lane-safety.sh sources it after its top-level analyze when
# WAAAGH_LANE_SAFETY_DUMP=tokens, and prints this dump instead of a decision. It reads only what the
# hook has kept since before #646 (tokenize, bare_count, var_names, MK, US, OP, RG), so the AST diff
# can inject it into an older lane-safety.sh too (--rev) and show what that one judged.
#
# Output, one row per line, tab-separated. A word's text has its quote marks spelled back as the
# characters they stand for, \ as \\, a tab as \t and a newline as \n:
#   w K ROLE X Q TEXT  a word of simple command K (1-based, in the tokenizer's order: a command, then
#                      its $(...) substitutions after it). ROLE: cmd (the command word: the first
#                      word that is no assignment or redirection), asg (NAME=... before it), arg,
#                      redir (a redirection operator, with its fd: 2>, >&, <<) or rword (its target).
#                      X: 1 when the word holds an expansion the hook cannot spell out. Q: 1 when
#                      any of it is quoted or escaped, ? when this tokenizer does not say (pre-#646).
#   p ( | )            a parenthesis the hook read as one the shell reads (subshell, function, array)
#   o OP               an operator that ends no command (after a `)`)
#   b WHY              a string the hook refuses unread ($'...' it cannot decode, $"...")
#   s ID               the commands after this row are substitution ID's
#   v NAME REC USES    a top-level assignment's NAME: REC yes when the hook recorded its literal
#                      value; USES, how often the hook counts NAME in the text other than as $NAME /
#                      ${NAME} (1 is the assignment alone). The hook expands $NAME only when REC is yes
#                      and USES is 1.

# dump_tokens TEXT: prints the dump of TEXT, the command the hook just analyzed.
# shellcheck disable=SC2154 # var_names, US, OP, MK, RG: lane-safety.sh, which sources this file
dump_tokens() {
  local text=$1 out names n m rec seen=" "
  out=$(tokenize "" 1 <<<"$text" | LC_ALL=C awk -v US="$US" -v OP="$OP" -v MK="$MK" -v RG="$RG" '
    function esc(s,   k, j, o, c) {
      o = ""
      for (k = 1; k <= length(s); k++) {
        c = substr(s, k, 1); j = index(MK, c)
        if (j) c = substr("{},()#^~*", j, 1)
        else if (c == RG) c = "<"
        else if (c == "\\") c = "\\\\"
        else if (c == "\t") c = "\\t"
        else if (c == "\n" || c == "\035") c = "\\n"
        o = o c
      }
      return o
    }
    BEGIN { FS = "\036"; k = 0; top = 1 }
    $1 == "subid" { top = 0; print "s\t" $2; next }
    $1 == "paren" { print "p\t" $2; next }
    $1 == "op" { print "o\t" $2; next }
    $1 == "bad" || $1 == "baddq" { print "b\t" $2; next }
    {
      n = split($2, t, US); if (!n) next
      k++; seen = 0; rw = 0; xf = $4; qf = (NF >= 5 ? $5 : "")
      for (i = 1; i <= n; i++) {
        w = t[i]; x = substr(xf, i, 1); q = (qf == "" ? "?" : substr(qf, i, 1))
        if (rw) { role = "rword"; rw = 0 }
        else if (substr(w, 1, 1) == OP) { role = "redir"; w = substr(w, 2); rw = 1 }
        else if (!seen && w ~ /^[A-Za-z_][A-Za-z0-9_]*(\[.*\])?\+?=/) role = "asg"
        else if (!seen) { role = "cmd"; seen = 1 }
        else role = "arg"
        if (role == "asg" && top) { nm = w; sub(/[[+=].*$/, "", nm); if (!(nm in shown)) { shown[nm] = 1; print "a\t" nm } }
        print "w\t" k "\t" role "\t" (x == "" ? "0" : x) "\t" q "\t" esc(w)
      }
    }')
  # The top-level assignment names (a rows) become v rows, after the words.
  names=$(awk -F'\t' '$1 == "a" { print $2 }' <<<"$out")
  [[ -z "$out" ]] || awk -F'\t' '$1 != "a"' <<<"$out"
  for n in $names ${var_names[@]+"${var_names[@]}"}; do
    [[ "$seen" != *" $n "* ]] || continue
    seen="$seen$n "
    rec=no
    for m in ${var_names[@]+"${var_names[@]}"}; do [[ "$m" != "$n" ]] || rec=yes; done
    printf 'v\t%s\t%s\t%s\n' "$n" "$rec" "$(bare_count "$n")"
  done
}
