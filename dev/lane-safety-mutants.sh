#!/usr/bin/env bash
# Targeted mutation testing of lane-safety.sh's decision sites (#643): each mutant weakens one
# refusal in a copy of the hook, the gate runs against the copy, and a mutant the gate still passes
# (a survivor) is a refusal no test pins down. The real file is never edited.
#
# Sites: every call of deny, ask, lane_deny or glob_refuse followed by a quoted or $ argument, or by
# a rule id (#638: a hyphenated lowercase word, `deny ls-x "msg"`) and then one, on a line that is not
# a comment (the regex in sites() below). Mutations replace only the function's name: the id stays. A site's id is the function it is in and
# its ordinal there (check_delete.3; "main" outside any function), so ids survive edits elsewhere in
# the file. Mutations per site:
#   drop    the call becomes `:`, so the refusal is never recorded (deny or ask turns into allow)
#   weaken  deny or lane_deny becomes ask (a deny turns into a question). Not generated for
#           glob_refuse: outside a lane it already asks, so `ask` would change only the message text
#           and a kill would measure the wording, not the decision.
#   negate  the guard on the same line is inverted: `X || CALL` becomes `X && CALL`, and
#           `if C; then CALL` becomes `if ! { C; }; then CALL` (only when the guard is on that line)
# A mutant that does not parse (bash -n) is counted invalid and not run.
#
# Usage: dev/lane-safety-mutants.sh [--max N] [--sites RE] [--shard K/N] [--out FILE] [--gate CMD]
#                                   [--target FILE] [-j N] [--timeout S] [--list]
#   --max N      run at most N mutants (after --sites and --shard)
#   --sites RE   only mutants whose id (site:mutation, e.g. check_delete.3:drop) matches the ERE RE
#   --shard K/N  only every Nth mutant, starting at the Kth (1 <= K <= N), for parallel CI jobs
#   --out FILE   the surviving and timed-out mutants (default stdout), a header row and then
#                site<TAB>line<TAB>mutation<TAB>description<TAB>outcome (survived or timeout). Each
#                row is appended as soon as it is decided, so a run cut off still leaves its findings.
#   --gate CMD   the gate, run by bash -c from the repository root with LANE_SAFETY set to the
#                mutated copy; exit 0 means it passed (the mutant survived). Default: the
#                deterministic contract suites (lane-safety, -gaps, -litvar, -quiet .bats) in a copy
#                of skills/, hooks/ and README.md, with bats --abort. Switch to the corpus replay
#                (dev/lane-safety-corpus.sh, #639) with --gate once it exists.
#   --target F   the script to mutate (default skills/orchestrate/scripts/lane-safety.sh); a target
#                other than the default needs --gate
#   -j N         bats jobs for the default gate (needs GNU parallel; default the CPUs, at most 8)
#   --timeout S  seconds per gate run, when timeout(1) exists (default 900). A gate that exits
#                124 or 137 (timeout, killed) judged nothing: the mutant is a `timeout`, listed
#                and counted apart, and left out of the score
#   --list       print the selected mutants (site, line, mutation, description) and exit
# Output: survivors as above (with a header row), and a summary on stderr. The gate runs once on
# the unmutated copy first: if that fails, the harness is broken.
# Exit: 0 it ran (survivors are findings, not failures) | 2 usage or harness error (a tool missing,
#       the gate failing on the unmutated file, the target changed under the run)
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
me=dev/lane-safety-mutants.sh

usage() { echo "usage: $me [--max N] [--sites RE] [--shard K/N] [--out FILE] [--gate CMD] [--target FILE] [-j N] [--timeout S] [--list]" >&2; exit 2; }
die() { echo "$me: $*" >&2; exit 2; }
need_val() { [[ $# -ge 2 ]] || die "$1 needs a value"; }
max="" filter="" shard="" out="" gate="" target="" jobs="" tmo=900 list=no
while (($#)); do
  case "$1" in
    --max) need_val "$@"; max=$2; shift 2 ;;
    --sites) need_val "$@"; filter=$2; shift 2 ;;
    --shard) need_val "$@"; shard=$2; shift 2 ;;
    --out) need_val "$@"; out=$2; shift 2 ;;
    --gate) need_val "$@"; gate=$2; shift 2 ;;
    --target) need_val "$@"; target=$2; shift 2 ;;
    -j) need_val "$@"; jobs=$2; shift 2 ;;
    --timeout) need_val "$@"; tmo=$2; shift 2 ;;
    --list) list=yes; shift ;;
    -h | --help) awk 'NR == 1 { next } /^#/ { print; next } { exit }' "$0"; exit 0 ;;
    *) echo "$me: unknown argument: $1" >&2; usage ;;
  esac
done
[[ -z "$max" || "$max" =~ ^[0-9]+$ ]] || die "--max needs a number"
[[ "$tmo" =~ ^[1-9][0-9]*$ ]] || die "--timeout needs a positive number"
sk=1 sn=1
if [[ -n "$shard" ]]; then
  [[ "$shard" =~ ^([1-9][0-9]*)/([1-9][0-9]*)$ ]] || die "--shard needs K/N (e.g. 2/4)"
  sk=${BASH_REMATCH[1]} sn=${BASH_REMATCH[2]}
  ((sk <= sn)) || die "--shard needs 1 <= K <= N"
fi
if [[ -z "$jobs" ]]; then
  jobs=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2)
  ((jobs <= 8)) || jobs=8
fi
[[ "$jobs" =~ ^[1-9][0-9]*$ ]] || die "-j needs a positive number"
if [[ -n "$target" ]]; then
  [[ -n "$gate" ]] || die "--target needs --gate (the default gate tests lane-safety.sh only)"
else
  target=$root/skills/orchestrate/scripts/lane-safety.sh
fi
[[ -f "$target" ]] || die "no target at $target"
target=$(cd "$(dirname "$target")" && pwd)/${target##*/}
command -v perl >/dev/null 2>&1 || die "perl not found"
if [[ -n "$filter" ]]; then
  rc=0; grep -E -- "$filter" </dev/null >/dev/null 2>&1 || rc=$?
  ((rc <= 1)) || die "--sites: not an extended regex: $filter"
fi

# No trailing slash (macOS TMPDIR has one): the suites compare paths built from TMPDIR as text.
tmp=${TMPDIR:-/tmp}
work=$(mktemp -d "${tmp%/}/lane-safety-mutants.XXXXXX")
cleanup() { chmod -R u+w "$work" 2>/dev/null || true; rm -rf "$work"; }
trap cleanup EXIT
trap 'exit 130' INT TERM

# sites FILE: one mutant per line: id<TAB>line<TAB>column<TAB>mutation<TAB>word<TAB>description.
sites() {
  perl -e '
    my ($f) = @ARGV; open my $in, "<", $f or die "cannot read $f\n";
    my $fn = "main"; my %k; my $ln = 0;
    while (my $l = <$in>) {
      $ln++; chomp $l;
      my $oneline = 0;
      if ($l =~ /^([A-Za-z_][A-Za-z0-9_]*)\(\) \{/) { $fn = $1; $oneline = ($l =~ /\}\s*$/) }
      elsif ($l =~ /^\}/) { $fn = "main"; next }
      if ($l !~ /^\s*#/) {
        (my $txt = $l) =~ s/^\s+//; $txt =~ s/\t/ /g; $txt = substr($txt, 0, 100);
        while ($l =~ /(?<![^\s;&|({)])(deny|ask|lane_deny|glob_refuse)(?= +(?:[a-z][a-z0-9]*(?:-[a-z0-9]+)+ +)?["\$])/g) {
          my ($w, $c) = ($1, $-[1]); my $id = "$fn." . ++$k{$fn};
          print join("\t", "$id:drop", $ln, $c, "drop", $w, "$w dropped (allow): $txt"), "\n";
          print join("\t", "$id:weaken", $ln, $c, "weaken", $w, "$w made ask: $txt"), "\n" if $w ne "ask" && $w ne "glob_refuse";
          my $pre = substr($l, 0, $c);
          if ($pre =~ /\|\|\s*$/ || $pre =~ /\b(?:if|elif) .+; then\s*$/) {
            print join("\t", "$id:negate", $ln, $c, "negate", $w, "guard of $w negated: $txt"), "\n";
          }
        }
      }
      $fn = "main" if $oneline;
    }' "$1"
}

# mutate SRC DST LINE COL MUTATION WORD: DST is SRC with the one mutation applied.
mutate() {
  perl -e '
    my ($src, $dst, $ln, $c, $op, $w) = @ARGV;
    open my $in, "<", $src or die "cannot read $src\n"; my @l = <$in>; close $in;
    my $s = $l[$ln - 1];
    substr($s, $c, length $w) eq $w or die "site moved: line $ln column $c is not $w\n";
    if ($op eq "drop") { substr($s, $c, length $w) = ":" }
    elsif ($op eq "weaken") { substr($s, $c, length $w) = "ask" }
    elsif ($op eq "negate") {
      my $pre = substr($s, 0, $c); my $rest = substr($s, $c);
      $pre =~ s/\|\|(\s*)$/&&$1/ or $pre =~ s/^(.*)\b(if|elif) (.+); then(\s*)$/$1$2 ! { $3; }; then$4/
        or die "no guard to negate on line $ln\n";
      $s = $pre . $rest;
    } else { die "unknown mutation $op\n" }
    $l[$ln - 1] = $s;
    open my $o, ">", $dst or die "cannot write $dst\n"; print $o @l; close $o;' "$@"
}

sites "$target" >"$work/all.tsv" || die "could not read the sites of $target"
[[ -s "$work/all.tsv" ]] || die "no decision sites in $target"
awk -F'\t' -v re="$filter" -v k="$sk" -v n="$sn" '
  re == "" || $1 ~ re { if (m++ % n == k - 1) print }' "$work/all.tsv" >"$work/picked.tsv"
total=$(wc -l <"$work/picked.tsv" | tr -d ' ')
if [[ -n "$max" ]]; then head -n "$max" "$work/picked.tsv" >"$work/run.tsv"; else cp "$work/picked.tsv" "$work/run.tsv"; fi

if [[ $list == yes ]]; then
  # id is site:mutation; print site and mutation as separate columns.
  awk -F'\t' -v OFS='\t' '{ s = $1; sub(/:.*/, "", s); m = $1; sub(/^[^:]*:/, "", m); print s, $2, m, $6 }' "$work/run.tsv"
  exit 0
fi

# The gate. The default mirrors skills/, hooks/ and README.md so the suites find the mutant where
# they look for lane-safety.sh; a custom gate gets the mutant in a directory of its own.
default_suites=(lane-safety.bats lane-safety-gaps.bats lane-safety-litvar.bats lane-safety-quiet.bats)
if [[ -z "$gate" ]]; then
  command -v bats >/dev/null 2>&1 || die "bats not found (the default gate runs the lane-safety suites)"
  mkdir -p "$work/tree"
  cp -R "$root/skills" "$root/hooks" "$root/README.md" "$work/tree/"
  mut=$work/tree/skills/orchestrate/scripts/lane-safety.sh
  jflag=()
  if ((jobs > 1)) && command -v parallel >/dev/null 2>&1; then jflag=(-j "$jobs"); fi
  gate_name="default: ${default_suites[*]}${jflag[*]:+ (bats ${jflag[*]})}"
else
  mkdir -p "$work/mut"
  mut=$work/mut/${target##*/}
  gate_name=$gate
fi
mkdir -p "$work/tmp"
have_timeout=""
for t in timeout gtimeout; do command -v "$t" >/dev/null 2>&1 && { have_timeout=$t; break; }; done

# run_gate: 0 when the gate passes on $mut.
run_gate() {
  local pre=()
  [[ -z "$have_timeout" ]] || pre=("$have_timeout" "$tmo")
  (
    cd "$root"
    export LANE_SAFETY="$mut" TMPDIR="$work/tmp"
    if [[ -z "$gate" ]]; then
      local s=$work/tree/skills/orchestrate/scripts files=() f
      for f in "${default_suites[@]}"; do files+=("$s/$f"); done
      ${pre[@]+"${pre[@]}"} bats --abort ${jflag[@]+"${jflag[@]}"} "${files[@]}"
    else
      ${pre[@]+"${pre[@]}"} bash -c "$gate"
    fi
  ) </dev/null >"$work/gate.log" 2>&1
}

sum_before=$(cksum <"$target")
cp "$target" "$mut"; chmod +x "$mut"
if ! run_gate; then
  echo "$me: the gate fails on the unmutated $target (harness error); its output:" >&2
  tail -n 40 "$work/gate.log" >&2
  exit 2
fi

killed=0 survived=0 timedout=0 invalid=0 n=0
# Rows go straight to the destination as they are decided: a run cut off keeps what it found.
found=${out:-$work/survivors.tsv}
printf 'site\tline\tmutation\tdescription\toutcome\n' >"$found"
start=$SECONDS
while IFS=$'\t' read -r id line col op word desc <&3; do
  n=$((n + 1))
  site=${id%%:*}
  if ! mutate "$target" "$mut" "$line" "$col" "$op" "$word" 2>"$work/mutate.err"; then
    echo "$me: $id: $(cat "$work/mutate.err")" >&2; invalid=$((invalid + 1)); continue
  fi
  chmod +x "$mut"
  if ! bash -n "$mut" 2>/dev/null; then invalid=$((invalid + 1)); echo "  $id: invalid (does not parse)" >&2; continue; fi
  grc=0
  run_gate || grc=$?
  if ((grc == 0)); then
    survived=$((survived + 1))
    printf '%s\t%s\t%s\t%s\tsurvived\n' "$site" "$line" "$op" "$desc" >>"$found"
    echo "  $id: survived" >&2
  elif ((grc == 124 || grc == 137)); then
    timedout=$((timedout + 1))
    printf '%s\t%s\t%s\t%s\ttimeout\n' "$site" "$line" "$op" "$desc" >>"$found"
    echo "  $id: timeout (gate exit $grc; not judged)" >&2
  else
    killed=$((killed + 1))
    echo "  $id: killed" >&2
  fi
done 3<"$work/run.tsv"

[[ "$(cksum <"$target")" == "$sum_before" ]] || die "$target changed during the run (harness error)"
[[ -n "$out" ]] || cat "$found"
ran=$((killed + survived))
score=n/a
((ran == 0)) || score="$((killed * 100 / ran))%"
{
  echo "lane-safety mutants: $n of $total selected ($(wc -l <"$work/all.tsv" | tr -d ' ') in all) in $((SECONDS - start))s"
  echo "  killed $killed, survived $survived, timeout $timedout, invalid $invalid; score $score"
  echo "  target: $target"
  echo "  gate: $gate_name"
} >&2
exit 0
