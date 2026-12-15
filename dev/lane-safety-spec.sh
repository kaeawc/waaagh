#!/usr/bin/env bash
# Spec lint of lane-safety.md (#640): the example commands the contract gives a verdict ("is
# denied", "stay allowed", "are refused") are rows of the lane-safety corpus, and the hook agrees
# with each of them.
#   1. Every code span in lane-safety.md that holds a blank (a command, not one word) is either
#      covered by a corpus row whose source is spec:<its line> (the row's cmd holds the span;
#      `...` or `…` in the span stands for any text, `\|` is `|`), or listed in the fragments
#      file (a fragment: `rm -r`, `-mindepth 1`, a placeholder such as `kill $(cat PIDFILE)`).
#      A span starting with `-` (an option) is a fragment without a listing.
#   2. Every spec:<line> row holds a span of that line, so a row cannot outlive the example it
#      checks; when the doc moved, the line the span is on now is named (--fix-lines moves it).
#   3. Every spec:<line> row is judged by lane-safety.sh in a fixture sandbox from its cwd class,
#      and the hook's decision must be the row's expected one, unless the known file names the
#      row with the issue filed for the disagreement. A known row the hook now agrees with fails too.
# The sandbox (mk_sandbox below): <lane> is a registered lane worktree of <checkout> (the main
# checkout, also in lane-forbidden), beside home ($HOME), scratch (the temp dir), state, decoy and
# outside; a row's command may name <lane> and <checkout>, which are replaced by their paths. The
# lane holds symlinks out of it (hm and d/hm to home, sx into the checkout, ...); a row whose rule id
# ends in @plain is judged in a sandbox whose lane has none, and one ending in @brackets in one that
# also has <lane>/[h]x/l -> $HOME (a link the hook cannot spell plainly, which every find scan asks);
# the sandbox judges with WAAAGH_LANE_CASEFOLD=no, and a rule id ending in @casefold with =yes.
# Cwd classes: lane (the lane worktree), main (the checkout, a session outside any lane), outside
# (a plain directory).
#
# Usage: dev/lane-safety-spec.sh [--doc FILE] [--corpus FILE] [--fragments FILE] [--known FILE]
#                                [-j N] [--list] [--fix-lines] [--no-judge]
#   --doc FILE        the contract (default skills/orchestrate/lane-safety.md)
#   --corpus FILE     the corpus (default testdata/lane-safety/corpus.tsv): cmd<TAB>cwd class<TAB>
#                     expected decision<TAB>rule id<TAB>source; `#` lines are comments
#   --fragments FILE  spans that are no example (default testdata/lane-safety/spec-fragments.txt),
#                     one per line as the doc spells it, or `@<line> <span>` for a fragment on
#                     that doc line only; `#` lines are comments
#   --known FILE      filed disagreements (default testdata/lane-safety/spec-known.tsv):
#                     source<TAB>cwd class<TAB>cmd<TAB>hook's decision<TAB>issue
#   -j N              hook calls at once (default the number of CPUs, at most 8)
#   --list            print the doc's spans (line<TAB>span) and exit, judging nothing
#   --fix-lines       first move the source of each spec row by the shift of the doc's lines
#                     around it, when the line it lands on holds its span (after an edit of the
#                     doc); a row whose example was deleted stays and is a finding; then lint
#   --no-judge        checks 1 and 2 only: no sandbox, no hook call
# Env: LANE_SAFETY (default skills/orchestrate/scripts/lane-safety.sh), the hook under test
# Exit: 0 every example has a row and the hook agrees | 1 a finding | 2 usage, or a tool missing (jq, perl, git)
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
hook=${LANE_SAFETY:-$root/skills/orchestrate/scripts/lane-safety.sh}
doc=$root/skills/orchestrate/lane-safety.md
corpus=$root/testdata/lane-safety/corpus.tsv
fragments=$root/testdata/lane-safety/spec-fragments.txt
known=$root/testdata/lane-safety/spec-known.tsv
jobs="" list="" fix="" judge=yes

usage() {
  echo "usage: dev/lane-safety-spec.sh [--doc FILE] [--corpus FILE] [--fragments FILE] [--known FILE] [-j N] [--list] [--fix-lines] [--no-judge]" >&2
  exit 2
}
while (($#)); do
  case "$1" in
    --doc) [[ $# -ge 2 ]] || usage; doc=$2; shift 2 ;;
    --corpus) [[ $# -ge 2 ]] || usage; corpus=$2; shift 2 ;;
    --fragments) [[ $# -ge 2 ]] || usage; fragments=$2; shift 2 ;;
    --known) [[ $# -ge 2 ]] || usage; known=$2; shift 2 ;;
    -j) [[ $# -ge 2 ]] || usage; jobs=$2; shift 2 ;;
    --list) list=yes; shift ;;
    --fix-lines) fix=yes; shift ;;
    --no-judge) judge=""; shift ;;
    -h | --help) awk 'NR == 1 { next } /^#/ { print; next } { exit }' "$0"; exit 0 ;;
    *) echo "dev/lane-safety-spec.sh: unknown argument: $1" >&2; usage ;;
  esac
done
for t in jq perl git; do
  command -v "$t" >/dev/null 2>&1 || { echo "dev/lane-safety-spec.sh: $t not found" >&2; exit 2; }
done
if [[ -z "$jobs" ]]; then
  jobs=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2)
  ((jobs <= 8)) || jobs=8
fi
[[ "$jobs" =~ ^[1-9][0-9]*$ ]] || { echo "dev/lane-safety-spec.sh: -j needs a positive number" >&2; exit 2; }
for f in "$doc" "$corpus" "$fragments"; do
  [[ -f "$f" ]] || { echo "dev/lane-safety-spec.sh: no such file: $f" >&2; exit 2; }
done

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# spans DOC: line<TAB>span for every code span (CommonMark: a run of N backticks up to the next run
# of exactly N; a newline inside, with the indent after it, is one blank; one blank is stripped from
# each end of a span that has one at both), `\|` read as `|`, kept when it holds a blank and does
# not start with `-`. A fenced block (``` or ~~~) is skipped: it is a snippet, not an example; a
# fence with no closing line is printed on stderr as a finding.
spans() {
  perl -e '
    local $/; my $t = <>; my $n = length $t; my $i = 0; my $line = 1;
    while ($i < $n) {
      my $c = substr($t, $i, 1);
      if ($c eq "\n") { $line++; $i++; next }
      if (($i == 0 || substr($t, $i - 1, 1) eq "\n") && substr($t, $i) =~ /^( {0,3})((`{3,})[^`\n]*|(~{3,})[^\n]*)\n/) {
        # A fenced block (``` or ~~~ up to its closing fence) is a snippet, not an example: skipped.
        my ($mark, $fl, $got, $open, $closed) = (defined $3 ? "`" : "~", length(defined $3 ? $3 : $4), length $&, $line, 0);
        $i += $got; $line++;
        while ($i < $n) {
          my $eol = index($t, "\n", $i); $eol = $n if $eol < 0; my $ln = substr($t, $i, $eol - $i);
          $i = $eol + 1; $line++ if $eol < $n;
          if ($ln =~ /^ {0,3}\Q$mark\E{$fl,}[ \t]*$/) { $closed = 1; last }
        }
        # A fence with no closing line runs to the end and would hide every example after it.
        print STDERR "spec:$open: a fence (" . ($mark x $fl) . ") with no closing line: every example after it is skipped\n" unless $closed;
        next;
      }
      if ($c eq "\\" && substr($t, $i + 1, 1) eq "`") { $i += 2; next }
      if ($c ne "`") { $i++; next }
      my ($run) = substr($t, $i) =~ /^(`+)/; my $k = length $run; my $j = $i + $k; my $end = -1;
      while ($j < $n) {
        if (substr($t, $j, 1) eq "`") {
          my ($r2) = substr($t, $j) =~ /^(`+)/;
          if (length $r2 == $k) { $end = $j; last }
          $j += length $r2; next;
        }
        $j++;
      }
      if ($end < 0) { $i += $k; next }
      my $s = substr($t, $i + $k, $end - $i - $k); my $nl = ($s =~ tr/\n//);
      $s =~ s/\n[ \t]*/ /g;
      $s = substr($s, 1, -1) if length($s) > 2 && $s =~ /^ / && $s =~ / $/ && $s =~ /\S/;
      $s =~ s/\\\|/|/g;
      print "$line\t$s\n" if $s =~ /\s/ && $s !~ /^\s/ && $s !~ /^-/;
      $line += $nl; $i = $end + $k;
    }' "$1"
}

if [[ -n "$list" ]]; then spans "$doc"; exit 0; fi

spans "$doc" >"$work/spans" 2>"$work/fences"
# rows: the corpus's spec rows, numbered by their line in the file, fields split by US (\037, so
# `read` keeps an empty one, which a tab, being IFS white space, would not):
# n US cmd US cwd US expected US rule US line
rows() {
  awk -F'\t' -v OFS='\037' '/^#/ || NF == 0 { next } $5 ~ /^spec:[0-9]+$/ { l = $5; sub(/^spec:/, "", l); print NR, $1, $2, $3, $4, l }' "$corpus" >"$work/rows"
}
rows
grep -v '^#' "$fragments" | grep -v '^[[:space:]]*$' >"$work/frags" || true
if [[ -f "$known" ]]; then grep -v '^#' "$known" | grep -v '^[[:space:]]*$' >"$work/known" || true; else : >"$work/known"; fi

findings=0
# An unclosed fence (spans() says so on stderr).
while IFS= read -r f; do echo "$f"; findings=$((findings + 1)); done <"$work/fences"
# Malformed rows: a cwd class or decision the lint does not know.
while IFS=$'\037' read -r n cmd cwd exp rule l; do
  case "$cwd" in lane | main | outside) ;; *) echo "corpus.tsv:$n: unknown cwd class '$cwd' (lane, main or outside)"; findings=$((findings + 1)) ;; esac
  case "$exp" in allow | ask | deny) ;; *) echo "corpus.tsv:$n: unknown decision '$exp' (allow, ask or deny)"; findings=$((findings + 1)) ;; esac
  [[ -n "$rule" ]] || { echo "corpus.tsv:$n: no rule id"; findings=$((findings + 1)); }
done <"$work/rows"

# 1 and 2: spans against rows. A row's own span is one equal to its cmd (`...` or `…` in the span
# matching any text), or one its cmd holds that is no row's whole cmd and no fragment: a part of a
# longer example, such as the script of `xargs -I{} sh -c '<script>'`. A part that is some row's
# whole quoted script ('<span>' or "<span>") is own only for the rows it is that of: `find src/{}
# -type f` is the example of `xargs -I{} sh -c 'find src/{} -type f'`, not of a row whose longer
# script holds it, which needs its own span (#749). A row is covered when its
# line holds an own span: `xargs rm -r` is not covered by the `xargs rm` of another row. A span that
# is an example on one line and a fragment on another (`xargs rm`) is listed as `@<line> <span>`,
# which exempts it on that line only.
# --fix-lines moves a row only by the doc's own shift around it: the rows nearest it above and below
# whose own span is on one line only say how far their lines went, and the row moves by one of those
# shifts when the line it lands on holds its own span (two such lines: it stays, ambiguous). A row
# whose example was deleted thus stays where it is, and the check reports it, even when a copy of
# its span is on another line.
cover() {
  perl -e '
    my ($mode, $spansf, $rowsf, $fragsf, $corpusf, $fragfile) = @ARGV;
    sub pat { my $s = shift; join ".*", map { quotemeta } split /\.\.\.|\x{2026}|\xe2\x80\xa6/, $s, -1 }
    my (@spans, %frag, %fragat, @rows, %whole);
    open my $fh, "<", $fragsf or die;
    while (<$fh>) { chomp; if (/^@(\d+) (.*)$/) { $fragat{"$1\t$2"} = 1 } else { $frag{$_} = 1 } }
    open $fh, "<", $spansf or die; while (<$fh>) { chomp; my ($l, $s) = split /\t/, $_, 2; my $p = pat($s); push @spans, [$l, $s, $p, qr/^$p$/s, qr/$p/s, qr/\x27$p\x27|"$p"/s] }
    sub isfrag { my $sp = shift; $frag{$sp->[1]} || $fragat{"$sp->[0]\t$sp->[1]"} }
    open $fh, "<", $rowsf or die; while (<$fh>) { chomp; my @f = split /\x1f/, $_, -1; push @rows, \@f }
    for my $sp (@spans) { $whole{$sp->[1]} //= (grep { $_->[1] =~ $sp->[3] } @rows) ? 1 : 0 }
    my %quoted; for my $sp (@spans) { $quoted{$sp->[1]} //= (grep { $_->[1] =~ $sp->[5] } @rows) ? 1 : 0 }
    sub own { my ($sp, $cmd) = @_; $cmd =~ $sp->[3] || (!isfrag($sp) && !$whole{$sp->[1]} && $cmd =~ $sp->[$quoted{$sp->[1]} ? 5 : 4]) }
    sub lines { my %u; sort { $a <=> $b } grep { !$u{$_}++ } @_ }
    my %at; for my $r (@rows) { $at{$r->[0]} = [lines(map { $_->[0] } grep { own($_, $r->[1]) } @spans)] }
    my ($bad, %move) = (0);
    if ($mode eq "fix") {
      # The shifts: old line -> how far it went, from each row whose own span is on one line only.
      my %d; for my $r (@rows) { my $o = $at{$r->[0]}; push @{$d{$r->[5]}}, $o->[0] - $r->[5] if @$o == 1 }
      my @old = sort { $a <=> $b } keys %d;
      # shifts L: the shifts of the nearest old lines above and below L that have one.
      my $shifts = sub { my $l = shift; my ($lo) = reverse grep { $_ < $l } @old; my ($hi) = grep { $_ > $l } @old;
        my %u; grep { !$u{$_}++ } map { @{$d{$_}} } grep { defined } $lo, $hi };
      # land L, LINES: the lines L lands on by a shift that hold the span (LINES).
      my $land = sub { my ($l, @to) = @_; my %h = map { $_ => 1 } @to; lines(grep { $h{$_} } map { $l + $_ } $shifts->($l)) };
      my $left = 0;
      for my $r (@rows) {
        my ($n, $cmd, $l) = @$r[0, 1, 5]; my @to = @{$at{$n}};
        next if grep { $_ == $l } @to;
        my @c = $land->($l, @to);
        if (@c == 1) { $move{$n} = $c[0]; next }
        $left++;
        print STDERR "lane-safety-spec: corpus.tsv:$n: spec:$l left in place: " . (@c ? "lines @c both hold `$cmd` where the doc moved" : "no line where the doc around it moved holds `$cmd`") . "\n";
      }
      # Two lines never become one by a shift: a row moved onto a line where a row from another old
      # line ends up, both owning a span of it, means one of two copies of the example went (#749).
      # It stays, and the check reports it; until no such pair is left.
      my %by = map { $_->[0] => $_ } @rows; my $merged = 1;
      while ($merged) {
        $merged = 0; my %end = map { $_->[0] => $move{$_->[0]} // $_->[5] } @rows;
        for my $n (sort { $a <=> $b } keys %move) {
          my ($cmd, $l, $to) = (@{$by{$n}}[1, 5], $move{$n});
          my ($m) = grep { $end{$_->[0]} == $to && $_->[5] != $l && do { my $o = $_->[1]; grep { $_->[0] == $to && own($_, $cmd) && own($_, $o) } @spans } } @rows;
          next unless $m;
          delete $move{$n}; $left++; $merged = 1;
          print STDERR "lane-safety-spec: corpus.tsv:$n: spec:$l left in place: line $to holds `$cmd` for spec:$m->[5] too, as if one copy went\n";
          last;
        }
      }
      open $fh, "<", $corpusf or die; my @lines = <$fh>; close $fh;
      for my $n (keys %move) { $lines[$n - 1] =~ s/\tspec:\d+(\r?\n?)$/\tspec:$move{$n}$1/ }
      open $fh, ">", $corpusf or die; print $fh @lines; close $fh;
      # An `@<line> <span>` fragment follows the doc the same way, to a line holding its span.
      open $fh, "<", $fragfile or die; my @fl = <$fh>; close $fh; my $fm = 0;
      for my $x (@fl) {
        next unless $x =~ /^@(\d+) (.*?)(\r?\n?)$/; my ($fl, $fs, $eol) = ($1, $2, $3);
        my @to = lines(map { $_->[0] } grep { $_->[1] eq $fs } @spans);
        next if grep { $_ == $fl } @to;
        my @c = $land->($fl, @to);
        if (@c != 1) { print STDERR "lane-safety-spec: fragment \@$fl $fs left in place\n"; next }
        $x = "\@$c[0] $fs$eol"; $fm++;
      }
      if ($fm) { open $fh, ">", $fragfile or die; print $fh @fl; close $fh }
      printf STDERR "lane-safety-spec: moved %d rows, %d fragments; %d rows left in place\n", scalar keys %move, $fm, $left; exit 0;
    }
    for my $r (@rows) {
      my ($n, $cmd, $l) = @$r[0, 1, 5]; my @to = @{$at{$n}};
      next if grep { $_ == $l } @to;
      print "corpus.tsv:$n: spec:$l holds no span of the row`s command `$cmd`" . (@to ? " (it is on line " . join(", ", @to) . " now; --fix-lines moves it if the lines around it moved the same way)" : " (the example is gone from the doc)") . "\n"; $bad++;
    }
    for my $sp (@spans) {
      my ($l, $s, $re) = @$sp[0, 1, 4]; next if isfrag($sp);
      next if grep { $_->[5] == $l && $_->[1] =~ $re } @rows;
      print "spec:$l: no corpus row for the example `$s` (add a row with source spec:$l, or list it in the fragments file)\n"; $bad++;
    }
    exit($bad > 255 ? 255 : $bad);
  ' "$@"
}
if [[ -n "$fix" ]]; then
  cover fix "$work/spans" "$work/rows" "$work/frags" "$corpus" "$fragments"
  rows
  grep -v '^#' "$fragments" | grep -v '^[[:space:]]*$' >"$work/frags" || true
fi
cover check "$work/spans" "$work/rows" "$work/frags" || findings=$((findings + $?))

nspans=$(wc -l <"$work/spans" | tr -d ' ')
nrows=$(wc -l <"$work/rows" | tr -d ' ')
if [[ -z "$judge" ]]; then
  echo "lane-safety-spec: $nspans spans, $nrows spec rows, not judged; $findings findings" >&2
  ((findings == 0)) || exit 1
  exit 0
fi

# 3: the hook's decision on each spec row.
mk_sandbox() {
  local s=$1
  mkdir -p "$s/home/.ssh" "$s/home/Library/Android/sdk" "$s/home/.gradle" "$s/decoy" "$s/outside" \
    "$s/scratch" "$s/state/o__r" "$s/main/src"
  echo k >"$s/home/.ssh/known_hosts"; echo b >"$s/home/.bashrc"; echo d >"$s/decoy/d.txt"
  echo r >"$s/main/README"; echo c >"$s/main/src/a.c"
  export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
  git -C "$s/main" init -q
  git -C "$s/main" add -A
  git -C "$s/main" -c user.name=o -c user.email=o@example.com commit -q -m init
  git -C "$s/main" worktree add -q "$s/lane" -b lane 2>/dev/null
  local l=$s/lane
  mkdir -p "$l/sub/a" "$l/build" "$l/src/build" "$l/out" "$l/d" "$l/d1/d2"
  echo f >"$l/f"; echo x >"$l/x"; echo a >"$l/a.txt"
  if [[ "${2:-}" == plain ]]; then mk_state "$s"; return; fi
  ln -s "$s/home" "$l/hm"
  ln -s "$s/home" "$l/d/hm"
  ln -s "$s/home" "$l/sub/a/hm"
  if [[ "${2:-}" == brackets ]]; then mkdir -p "$l/[h]x"; ln -s "$s/home" "$l/[h]x/l"; fi
  ln -s src "$l/s2"
  ln -s ../main/src "$l/sx"
  ln -s ../outside "$l/link"
  mk_state "$s"
}
mk_state() {
  local l=$1/lane s=$1
  printf '%s\twork/1-x\t1\tsrc/\tlane-agent\tactive\n' "$l" >"$s/state/o__r/lanes.tsv"
  printf '%s\n' "$s/main" >"$s/state/lane-forbidden"
}
hook_env() {
  local s=$1
  export HOME="$s/home" WAAAGH_LANE_TEMP="$s/scratch" ORCHESTRATE_STATE_DIR="$s/state" WAAAGH_LANE_CASEFOLD=no
  unset CDPATH ANDROID_HOME ANDROID_SDK_ROOT WAAAGH_LANE_ROOT WAAAGH_LANE_ALLOW WAAAGH_PROTECTED_PATHS \
    WAAAGH_LANE_SAFETY ANDROID_SERIAL TMPDIR WAAAGH_QUIET_RM_OK GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR \
    WAAAGH_OWNER_SIBLING_WORKTREES WAAAGH_SUBAGENT_ASK
}
# judge S CWD CMD: prints allow, ask, deny or error (the hook failed).
judge() {
  local s=$1 out rc=0 cmd=$3 d
  case "$2" in lane) d=$s/lane ;; main) d=$s/main ;; *) d=$s/outside ;; esac
  cmd=${cmd//<lane>/$s/lane}
  cmd=${cmd//<checkout>/$s/main}
  out=$(jq -cn --arg c "$cmd" --arg d "$d" '{tool_name: "Bash", tool_input: {command: $c}, cwd: $d}' | (cd "$d" && "$hook")) || rc=$?
  if ((rc != 0)); then echo error; return; fi
  if [[ -z "$out" ]]; then echo allow; else jq -r '.hookSpecificOutput.permissionDecision // "allow"' <<<"$out"; fi
}

sb=$(cd "$work" && pwd)/s
mk_sandbox "$sb"
mk_sandbox "$sb-plain" plain
mk_sandbox "$sb-brackets" brackets
for ((k = 0; k < jobs; k++)); do
  (
    hook_env "$sb"
    awk -v j="$jobs" -v k="$k" '(NR - 1) % j == k' "$work/rows" | while IFS=$'\037' read -r n cmd cwd exp rule l; do
      x=$sb
      case "$rule" in *@plain) x=$sb-plain ;; *@brackets) x=$sb-brackets ;; esac
      hook_env "$x"
      case "$rule" in *@casefold) export WAAAGH_LANE_CASEFOLD=yes ;; esac
      v=$(judge "$x" "$cwd" "$cmd")
      printf '%s\t%s\n' "$n" "$v"
    done >"$work/verdicts.$k"
  ) &
done
wait
cat "$work"/verdicts.* | sort -n >"$work/verdicts"

# Compare each row with the hook's verdict on it (verdicts: n<TAB>decision).
disagree=0 knownn=0
while IFS=$'\037' read -r n cmd cwd exp rule l; do
  got=$(awk -F'\t' -v n="$n" '$1 == n { print $2; exit }' "$work/verdicts")
  issue=$(S="spec:$l" W="$cwd" C="$cmd" awk -F'\t' '$1 == ENVIRON["S"] && $2 == ENVIRON["W"] && $3 == ENVIRON["C"] { print $4 "\t" $5; exit }' "$work/known")
  if [[ "$got" == "$exp" ]]; then
    if [[ -n "$issue" ]]; then
      echo "corpus.tsv:$n: spec:$l ($cwd) \`$cmd\`: the hook now agrees ($exp); drop it from the known file (${issue#*$'\t'})"
      findings=$((findings + 1))
    fi
    continue
  fi
  if [[ -n "$issue" && "${issue%%$'\t'*}" == "$got" ]]; then
    knownn=$((knownn + 1))
    echo "known: spec:$l ($cwd) \`$cmd\`: doc says $exp, hook says $got (${issue#*$'\t'})" >&2
    continue
  fi
  echo "corpus.tsv:$n: spec:$l ($cwd) \`$cmd\`: doc says $exp, the hook says $got [$rule]"
  disagree=$((disagree + 1)) findings=$((findings + 1))
done <"$work/rows"

echo "lane-safety-spec: $nspans spans, $nrows spec rows, $disagree disagreements, $knownn known; $findings findings" >&2
((findings == 0)) || exit 1
