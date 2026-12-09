#!/usr/bin/env bash
# Merge the base branch into a worktree's branch for append-mostly registries (method tables, docs
# tables, Cargo.toml, module lists, JSON maps): resolve a conflict that only adds rows on both sides,
# then check the merge result for duplicate keys, raised budget baselines and the repository's
# declared checks. Never rewrites history, never pushes (#458).
#
# Usage: registry-merge.sh --worktree DIR [--base BRANCH] [--repo OWNER/REPO] [--no-commit]
#   --base   the branch to merge from origin (default: origin's HEAD branch, else main)
#   --repo   picks the state dir (default: read from origin's GitHub URL, no gh call)
# Registry files: the patterns of <state dir>/merge-sensitive and ORCHESTRATE_MERGE_SENSITIVE, read
#   as merge-sensitive.sh reads them (a `dir/` prefix or a bash glob where `*` also matches `/`).
# Steps: fetch; merge origin/BASE without committing. Each conflicted registry file is resolved from
#   git's stages (:1 base, :2 ours, :3 theirs) only when each side is the base plus inserted lines
#   (no base line changed or removed on either side) and all three are text (no NUL byte, no
#   `Binary files` diff, no `binary` or `-text` attribute). Each side's inserted lines at one spot
#   stay together as one block, next to the base row before them; lines are never interleaved.
#   When both sides insert at the same spot, identical blocks go in once. Different blocks are
#   placed only inside a run of rows: the base line above is a row (not blank, not a `#` line, not
#   a TOML [table] or [[array]] header, not a line that opens a `{`/`[` scope), and every line of
#   both blocks is a row of the same kind (a Markdown table row `| ... |` after a table row, any
#   other row after any other row) with no blank line, `#` line, header or unbalanced bracket.
#   Then the two blocks go in key order (a Markdown table's first cell, a TOML key, a JSON "key",
#   else the line) when that keeps the rows from the line above through both blocks to the line
#   below sorted, else ours then theirs. Anything else at one spot is refused ("both sides insert
#   at the same place across a table boundary"): a block that opens a new table or section would
#   take the other side's rows into it. Equal lines inside different blocks both stay; the
#   duplicate check then decides. The resolved file is staged. Anything else (an edited or
#   removed row, a side that deleted the file, a file with no base, a binary file) and every
#   conflicted non-registry file stops it.
#   Then, on the merge result:
#   - duplicate keys in the registry files the merge changed: TOML (a key twice in one table, a
#     [table] header twice; [[array]] tables may repeat, and each one opens a fresh scope for its
#     [array.sub] tables), JSON objects one key per line (a key twice in one object, read line by
#     line), Markdown tables (a first-column value twice in one table; `\|` is not a cell break)
#     and lists (an item's text twice under one parent of one list: `- x`, `* x`, `+ x`, `1. x`),
#     any other text file (a line with a letter or digit, not in the merge base, put in twice).
#     CRLF line ends are read as LF. Only a duplicate the merge introduced stops it: a key that
#     repeats more often in the result than on either side ("dup: ..."); one already repeated on
#     a side is reported as "warn: dup (pre-existing): ..." and does not stop it;
#   - budget baselines: each `budget: PATH` line of <state dir>/registry-checks names a checked-in
#     baseline; every number in it (signed decimals; a comma always separates numbers, so write
#     2100, not 2,100, which reads as 2 and 100), in order, must be no
#     larger than on the base branch (a file with a different count of numbers is refused too; a
#     file new to the base branch is not compared);
#   - checks: every other non-blank, non-# line of <state dir>/registry-checks is a command, run with
#     bash in DIR (a lockfile check, a budget test, a cross-target lint). It must pass and must
#     change no file (regenerating is regen-merge.sh's work, from generated-files.tsv).
#   All pass: commit the merge (unless --no-commit: it stays staged). Up to date or a fast-forward:
#   nothing to check. On any failure the merge is aborted (`git merge --abort`; after checks ran,
#   also reset and clean what they wrote): the worktree is left clean at its pre-merge HEAD, and
#   the output names each file and reason.
# Output: "resolved: PATH" per resolved file; "conflict: PATH (REASON)" per file that stopped it;
#   "dup: FILE: KEY (lines A, B)" | "warn: dup (pre-existing): FILE: KEY (lines A, B)";
#   "budget: PATH: raised A -> B (number N)"; "check ok: CMD" | "check failed (exit N): CMD" |
#   "check changed files: CMD"; last line "up-to-date" | "merged clean (fast-forward)" |
#   "merged clean" | "merged, resolved: PATHS" | "stopped: REASON".
# Exit: 0 merged or up to date | 2 usage / not a clean worktree | 3 a conflict it cannot resolve |
#   4 duplicate keys | 5 a declared check failed | 6 a budget baseline raised | 7 the merge commit
#   failed (git's reason follows "stopped:", e.g. commit signing). 3-7: the merge was aborted.
set -euo pipefail
# This script's directory with no subshell or dirname process: every script start pays for it (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"

wt="" base="" repo="" commit=yes
while (($#)); do
  case "$1" in
    --worktree) wt=$2; shift 2 ;;
    --base) base=$2; shift 2 ;;
    --repo) repo=$2; shift 2 ;;
    --no-commit) commit=no; shift ;;
    -h | --help) orch_usage; exit 0 ;;
    *) echo "registry-merge.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done
[[ -n "$wt" ]] || { orch_usage >&2; exit 2; }
# Paths verbatim: no octal quoting of non-ASCII names (every listing below also uses -z).
g() { git -C "$wt" -c core.quotePath=false "$@"; }
# Untracked files count (whatever status.showUntrackedFiles says): a failed check is cleaned up
# with `git clean`, which must find nothing of anyone else's.
[[ -z "$(g status --porcelain --untracked-files=normal)" ]] || { echo "registry-merge.sh: worktree $wt is not clean" >&2; exit 2; }

if [[ -z "$repo" ]] && url=$(g remote get-url origin 2>/dev/null); then _orch_url_slug_into repo "$url"; fi
sd=""
if [[ -n "$repo" ]]; then orch_state_root_into sd; sd="$sd/${repo//\//__}"; fi

# clean: stdin without comments, blanks, surrounding space or repeats.
clean() { sed -e 's/#.*//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' | awk 'NF && !seen[$0]++'; }
patterns=$({
  [[ -z "$sd" || ! -f "$sd/merge-sensitive" ]] || cat "$sd/merge-sensitive"
  printf '%s\n' "${ORCHESTRATE_MERGE_SENSITIVE:-}" | tr ',' '\n'
} | clean)
is_registry() {
  local p
  while IFS= read -r p; do
    [[ -n "$p" ]] || continue
    if [[ "$p" == */ ]]; then [[ "$1" != "$p"* ]] || return 0; continue; fi
    # shellcheck disable=SC2053  # the pattern is a glob on purpose
    [[ "$1" != $p ]] || return 0
  done <<<"$patterns"
  return 1
}

orch_git_net -C "$wt" fetch -q origin
if [[ -z "$base" ]]; then
  base=$(g symbolic-ref -q --short refs/remotes/origin/HEAD 2>/dev/null || echo origin/main)
  base=${base#origin/}
fi

before=$(g rev-parse HEAD)
merged=yes
g merge --no-edit --no-commit "origin/$base" >/dev/null 2>&1 || merged=no
if [[ "$merged" == yes && -z "$(g rev-parse -q --verify MERGE_HEAD || true)" ]]; then
  if [[ "$(g rev-parse HEAD)" == "$before" ]]; then echo "up-to-date"; else echo "merged clean (fast-forward)"; fi
  exit 0
fi
[[ -n "$(g rev-parse -q --verify MERGE_HEAD || true)" ]] || { echo "stopped: the merge failed before it started"; exit 3; }

tmp=$(mktemp -d "${TMPDIR:-/tmp}/registry-merge.XXXXXX")
trap 'rm -rf "$tmp"' EXIT

# stop CODE REASON: abort the merge, leave the worktree clean at its pre-merge HEAD, report, exit.
# The worktree was clean when we started (checked above), so a hard reset and `git clean` after a
# check ran drop only what the merge and the checks wrote.
checks_ran=no
stop() {
  g merge --abort >/dev/null 2>&1 || true
  if [[ "$checks_ran" == yes ]]; then g reset -q --hard "$before"; g clean -qfd; fi
  echo "stopped: $2"
  exit "$1"
}

# has_nul FILE: the file holds a NUL byte.
has_nul() { (($(LC_ALL=C tr -d '\000' <"$1" | wc -c) != $(wc -c <"$1"))); }
# binary_attr PATH: git's attributes mark PATH binary or not text.
binary_attr() {
  local p a v
  while IFS= read -r -d '' p && IFS= read -r -d '' a && IFS= read -r -d '' v; do
    if [[ "$a" == binary && "$v" == set ]]; then return 0; fi
    if [[ "$a" == text && "$v" == unset ]]; then return 0; fi
  done < <(g check-attr -z binary text -- "$1")
  return 1
}

# inserts BASE SIDE -> "ANCHOR<TAB>LINE" for each line SIDE inserts after base line ANCHOR (0: at the
# top). Fails when SIDE changes or removes a base line, or git sees a binary file.
inserts() {
  local rc=0
  git diff --no-index --no-color --no-ext-diff --no-textconv -U0 --diff-algorithm=myers -- "$1" "$2" >"$tmp/diff" || rc=$?
  ((rc <= 1)) || return 2
  awk '
    /^Binary files / { bad = 1; exit }
    /^@@ / {
      split($2, o, ","); a = substr(o[1], 2)
      if (o[2] != "0") { bad = 1; exit }
      next
    }
    /^\+\+\+ / || /^--- / || /^diff / || /^index / || /^\\/ { next }
    /^\+/ { print a "\t" substr($0, 2); next }
    /^-/ { bad = 1; exit }
    END { exit bad }
  ' "$tmp/diff"
}

# The merged file from the base and both sides' inserts (see the header for the order).
weave() {
  awk -F'\t' '
    function key(s,  t) {
      t = s; sub(/\r$/, "", t)
      if (t ~ /^[ \t]*\|/) { gsub(/\\\|/, "\001", t); sub(/^[ \t]*\|[ \t]*/, "", t); sub(/[ \t]*\|.*$/, "", t); gsub(/\001/, "\\|", t); return t }
      if (t ~ /^[ \t]*\[\[?[^]]+\]\]?[ \t]*(#.*)?$/) { sub(/^[ \t]*\[+[ \t]*/, "", t); sub(/[ \t]*\].*$/, "", t); return t }
      if (t ~ /^[ \t]*"[^"]*"[ \t]*:/) { sub(/^[ \t]*"/, "", t); sub(/".*$/, "", t); return t }
      if (t ~ /^[ \t]*[A-Za-z0-9_.-]+[ \t]*=/) { sub(/^[ \t]*/, "", t); sub(/[ \t]*=.*$/, "", t); return t }
      sub(/^[ \t]+/, "", t); sub(/[ \t]+$/, "", t); return t
    }
    # kind LINE: blank, head (a `#` line, a TOML [table] or [[array]] header), trow (a Markdown
    # table row) or row (anything else).
    function kind(s,  t) {
      t = s; sub(/\r$/, "", t)
      if (t ~ /^[ \t]*$/) return "blank"
      if (t ~ /^#/ || t ~ /^[ \t]*\[\[?[^]]+\]\]?[ \t]*(#.*)?$/) return "head"
      if (t ~ /^[ \t]*\|/) return "trow"
      return "row"
    }
    # depth LINE: opening minus closing brackets, quoted strings left out.
    function depth(s,  t) { t = s; gsub(/"([^"\\]|\\.)*"/, "", t); return gsub(/[[{]/, "", t) - gsub(/[]}]/, "", t) }
    # rows SIDE ANCHOR KIND: every line of the side block is a row of KIND, its brackets balanced.
    function rows(side, k, want,  i, d) {
      d = 0
      for (i = 1; i <= n[side, k]; i++) {
        if (kind(r[side, k, i]) != want) return 0
        d += depth(r[side, k, i]); if (d < 0) return 0
      }
      return d == 0
    }
    # inrun ANCHOR: both blocks are rows of the run of rows that the base line ANCHOR belongs to.
    function inrun(k,  a) {
      if (k < 1) return 0
      a = kind(b[k])
      if ((a != "row" && a != "trow") || depth(b[k]) > 0) return 0
      return rows("o", k, a) && rows("t", k, a)
    }
    # ordered ANCHOR A C: the line above, block A, block C and the line below (a row of its kind) are in key order.
    function ordered(k, a, c,  p, i, x) {
      p = key(b[k])
      for (i = 1; i <= n[a, k]; i++) { x = key(r[a, k, i]); if (x < p) return 0; p = x }
      for (i = 1; i <= n[c, k]; i++) { x = key(r[c, k, i]); if (x < p) return 0; p = x }
      if (k < nb && kind(b[k + 1]) == kind(b[k]) && key(b[k + 1]) < p) return 0
      return 1
    }
    function same(k,  i) {
      if (n["o", k] != n["t", k]) return 0
      for (i = 1; i <= n["o", k]; i++) if (r["o", k, i] != r["t", k, i]) return 0
      return 1
    }
    function block(side, k,  i) { for (i = 1; i <= n[side, k]; i++) print r[side, k, i] }
    function emit(k) {
      if (!n["o", k] || !n["t", k]) { block("o", k); block("t", k); return }
      if (same(k)) { block("o", k); return }
      if (!inrun(k)) exit 3
      if (!ordered(k, "o", "t") && ordered(k, "t", "o")) { block("t", k); block("o", k); return }
      block("o", k); block("t", k)
    }
    FILENAME == ARGV[1] { b[++nb] = $0; next }
    { side = (FILENAME == ARGV[2]) ? "o" : "t"; k = $1 + 0; r[side, k, ++n[side, k]] = substr($0, index($0, "\t") + 1) }
    END { for (k = 0; k <= nb; k++) { if (k >= 1) print b[k]; emit(k) } }
  ' "$1" "$2" "$3"
}

# resolve PATH -> 0 and the merged file staged, or the reason on stdout and 1.
resolve() {
  local p=$1 f
  g cat-file -e ":1:$p" 2>/dev/null || { echo "no common base"; return 1; }
  g cat-file -e ":2:$p" 2>/dev/null || { echo "deleted on our side"; return 1; }
  g cat-file -e ":3:$p" 2>/dev/null || { echo "deleted on the base branch"; return 1; }
  if binary_attr "$p"; then echo "binary or not a text file"; return 1; fi
  g cat-file blob ":1:$p" >"$tmp/b"; g cat-file blob ":2:$p" >"$tmp/o"; g cat-file blob ":3:$p" >"$tmp/t"
  for f in b o t; do if has_nul "$tmp/$f"; then echo "binary or not a text file"; return 1; fi; done
  inserts "$tmp/b" "$tmp/o" >"$tmp/oi" || { echo "a base row changed or removed on our side"; return 1; }
  inserts "$tmp/b" "$tmp/t" >"$tmp/ti" || { echo "a base row changed or removed on the base branch"; return 1; }
  weave "$tmp/b" "$tmp/oi" "$tmp/ti" >"$tmp/w" || { echo "both sides insert at the same place across a table boundary"; return 1; }
  cat "$tmp/w" >"$wt/$p"
  g add -- "$p"
}

resolved=() left=0
while IFS= read -r -d '' path; do
  if is_registry "$path"; then
    if why=$(resolve "$path"); then resolved+=("$path"); echo "resolved: $path"; continue; fi
  else
    why="not a registry file"
  fi
  echo "conflict: $path ($why)"; left=$((left + 1))
done < <(g diff --name-only -z --diff-filter=U)
((left == 0)) || stop 3 "$left conflicted file(s) it cannot resolve; merge aborted"

# Duplicate scanners: FILE -> "KEY<TAB>FIRST LINE<TAB>THIS LINE" for each repeat of a key in its scope.
dups_toml() {
  awk '
    { line = $0; sub(/\r$/, "", line) }
    ml { if (gsub(/"""|'"'''"'/, "&", line) % 2) ml = 0; next }
    line ~ /^[ \t]*\[\[[ \t]*[A-Za-z0-9_."'"'"' -]+[ \t]*\]\][ \t]*(#.*)?$/ { t = line; sub(/^[ \t]*\[\[[ \t]*/, "", t); sub(/[ \t]*\]\].*$/, "", t); arr = t; aid = t "#" NR; tbl = aid; name = t; next }
    line ~ /^[ \t]*\[[ \t]*[A-Za-z0-9_."'"'"' -]+[ \t]*\][ \t]*(#.*)?$/ {
      t = line; sub(/^[ \t]*\[[ \t]*/, "", t); sub(/[ \t]*\].*$/, "", t); name = t
      tbl = (arr != "" && index(t, arr ".") == 1) ? aid "/" t : t
      if (tbl in hdr) printf "[%s]\t%d\t%d\n", t, hdr[tbl], NR; else hdr[tbl] = NR
      next
    }
    line ~ /^[ \t]*("[^"]*"|[A-Za-z0-9_.-]+)[ \t]*=/ {
      k = line; sub(/^[ \t]*/, "", k); sub(/[ \t]*=.*$/, "", k); gsub(/"/, "", k)
      id = tbl SUBSEP k
      if (id in seen) printf "%s\t%d\t%d\n", (name == "" ? k : name "." k), seen[id], NR; else seen[id] = NR
      v = line; sub(/^[^=]*=/, "", v)
      if (gsub(/"""|'"'''"'/, "&", v) % 2) ml = 1
    }
  ' "$1"
}
dups_json() {
  awk '
    BEGIN { top = 0; id[0] = 0; ids = 0 }
    {
      line = $0
      if (match(line, /^[ \t]*"([^"\\]|\\.)*"[ \t]*:/)) {
        k = substr(line, RSTART, RLENGTH); sub(/^[ \t]*"/, "", k); sub(/"[ \t]*:$/, "", k)
        c = id[top] SUBSEP k
        if (c in seen) printf "%s\t%d\t%d\n", k, seen[c], NR; else seen[c] = NR
      }
      gsub(/"([^"\\]|\\.)*"/, "", line)
      for (i = 1; i <= length(line); i++) {
        ch = substr(line, i, 1)
        if (ch == "{" || ch == "[") id[++top] = ++ids
        else if ((ch == "}" || ch == "]") && top > 0) top--
      }
    }
  ' "$1"
}
dups_md() {
  awk '
    { sub(/\r$/, "") }
    # A list item: its text is the key, in the scope of its parent item in this list.
    match($0, /^[ \t]*([-*+]|[0-9]+[.)])[ \t]+/) {
      row = 0; tbl++; lead = $0; sub(/[^ \t].*$/, "", lead); ind = length(lead)
      while (sp > 0 && sind[sp] >= ind) sp--
      k = substr($0, RSTART + RLENGTH); sub(/[ \t]+$/, "", k)
      c = "L" lst SUBSEP (sp ? sline[sp] : 0) SUBSEP k
      sind[++sp] = ind; sline[sp] = NR
      if (k == "") next
      if (c in seen) printf "%s\t%d\t%d\n", k, seen[c], NR; else seen[c] = NR
      next
    }
    # Blank and indented lines continue a list; any other line ends it.
    !/^[ \t]*\|/ { row = 0; tbl++; if ($0 !~ /^([ \t].*)?$/) { lst++; sp = 0 } next }
    {
      row++; lst++; sp = 0
      if (row == 1 || $0 ~ /^[ \t]*\|[ \t:|-]*$/) next
      k = $0; gsub(/\\\|/, "\001", k); sub(/^[ \t]*\|[ \t]*/, "", k); sub(/[ \t]*\|.*$/, "", k); gsub(/\001/, "\\|", k)
      if (k == "") next
      c = tbl SUBSEP k
      if (c in seen) printf "%s\t%d\t%d\n", k, seen[c], NR; else seen[c] = NR
    }
  ' "$1"
}
# Any other text file: a trimmed line with a letter or digit is its own key, the file one scope.
dups_plain() {
  awk '
    { l = $0; sub(/\r$/, "", l); sub(/^[ \t]+/, "", l); sub(/[ \t]+$/, "", l) }
    l ~ /[A-Za-z0-9]/ { if (l in seen) printf "%s\t%d\t%d\n", l, seen[l], NR; else seen[l] = NR }
  ' "$1"
}
# side REV PATH OUT: PATH's content at REV into OUT (empty when REV has no such file).
side() { if g cat-file -e "$1:$2" 2>/dev/null; then g cat-file blob "$1:$2" >"$3"; else : >"$3"; fi; }

fail=0
note() { if ((fail == 0)); then fail=$1; fi; }
mbase=$(g merge-base HEAD MERGE_HEAD 2>/dev/null || true)
while IFS= read -r -d '' path; do
  [[ -f "$wt/$path" ]] || continue
  is_registry "$path" || continue
  if has_nul "$wt/$path"; then continue; fi
  case "$path" in
    *.toml) scan=dups_toml ;;
    *.json) scan=dups_json ;;
    *.md | *.markdown) scan=dups_md ;;
    *) scan=dups_plain ;;
  esac
  side HEAD "$path" "$tmp/s-o"; side MERGE_HEAD "$path" "$tmp/s-t"; : >"$tmp/s-b"
  if [[ "$scan" == dups_plain && -n "$mbase" ]]; then side "$mbase" "$path" "$tmp/s-b"; fi
  "$scan" "$tmp/s-o" >"$tmp/d-o"; "$scan" "$tmp/s-t" >"$tmp/d-t"; "$scan" "$wt/$path" >"$tmp/d-m"
  # A key the merge repeats more often than either side does is new; for a plain file only a
  # line the merge base did not have counts (a line the file already repeats is its pattern).
  out=$(awk -F'\t' -v f="$path" '
    FILENAME == ARGV[1] { o[$1]++; next }
    FILENAME == ARGV[2] { t[$1]++; next }
    FILENAME == ARGV[3] { l = $0; sub(/\r$/, "", l); sub(/^[ \t]+/, "", l); sub(/[ \t]+$/, "", l); inbase[l] = 1; next }
    { m[$1]++; row[++nr] = $0 }
    END {
      for (i = 1; i <= nr; i++) {
        split(row[i], x, "\t"); k = x[1]
        if (m[k] > o[k] && m[k] > t[k] && !(k in inbase)) printf "dup: %s: %s (lines %s, %s)\n", f, k, x[2], x[3]
        else printf "warn: dup (pre-existing): %s: %s (lines %s, %s)\n", f, k, x[2], x[3]
      }
    }
  ' "$tmp/d-o" "$tmp/d-t" "$tmp/s-b" "$tmp/d-m")
  if [[ -n "$out" ]]; then echo "$out"; fi
  if [[ "$out" == dup:* || "$out" == *$'\n'dup:* ]]; then note 4; fi
done < <({ g diff --name-only -z HEAD; g diff --name-only -z MERGE_HEAD; } | sort -zu)

checks="${sd:+$sd/registry-checks}"
[[ -n "$checks" && -f "$checks" ]] || checks=/dev/null
# numbers: every signed decimal in stdin, one per line; a comma separates numbers (`12,300` is 12
# and 300), so a CSV baseline is read field by field.
numbers() { grep -oE -- '-?[0-9]+(\.[0-9]+)?' || true; }
while IFS= read -r spec; do
  bp=${spec#budget:}; bp=${bp#"${bp%%[![:space:]]*}"}
  g cat-file -e "MERGE_HEAD:$bp" 2>/dev/null || continue
  g show "MERGE_HEAD:$bp" | numbers >"$tmp/was"
  if [[ -f "$wt/$bp" ]]; then numbers <"$wt/$bp" >"$tmp/now"; else : >"$tmp/now"; fi
  if [[ "$(wc -l <"$tmp/was")" != "$(wc -l <"$tmp/now")" ]]; then
    echo "budget: $bp: the count of numbers changed, cannot compare"; note 6; continue
  fi
  out=$(paste "$tmp/was" "$tmp/now" | awk -v f="$bp" '$2 + 0 > $1 + 0 { printf "budget: %s: raised %s -> %s (number %d)\n", f, $1, $2, NR }')
  if [[ -n "$out" ]]; then echo "$out"; note 6; fi
done < <(clean <"$checks" | grep -E '^budget:' || true)

while IFS= read -r cmd; do
  checks_ran=yes
  snap=$(g status --porcelain --untracked-files=normal)
  rc=0
  (cd "$wt" && bash -c "$cmd") >"$tmp/check.log" 2>&1 </dev/null || rc=$?
  if ((rc != 0)); then echo "check failed (exit $rc): $cmd"; tail -n 5 "$tmp/check.log" | sed 's/^/  /'; note 5; continue; fi
  if [[ "$(g status --porcelain --untracked-files=normal)" != "$snap" ]]; then echo "check changed files: $cmd"; note 5; continue; fi
  echo "check ok: $cmd"
done < <(sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' "$checks" | grep -vE '^(#|budget:|$)' || true)

case "$fail" in
  4) stop 4 "duplicate keys; merge aborted" ;;
  5) stop 5 "a declared check failed; merge aborted" ;;
  6) stop 6 "a budget baseline was raised; merge aborted" ;;
esac
if [[ "$commit" == yes ]] && ! err=$(g commit -q --no-edit 2>&1); then
  checks_ran=yes
  stop 7 "the merge commit failed: $(printf '%s\n' "$err" | awk 'NF { s = s (s == "" ? "" : "; ") $0 } END { print s }'); merge aborted"
fi
if ((${#resolved[@]})); then echo "merged, resolved: ${resolved[*]}"; else echo "merged clean"; fi
