#!/usr/bin/env bash
# Oracle test of lane-safety.sh (#490): generate shell commands from the families that have bitten
# (rm, unlink, rmdir, mv, cp, ln, install, rsync, find -exec/-execdir/-delete, xargs, redirections,
# tee, truncate, sed -i, dd, literal variables, cd, sh -c/eval), with globs, symlinks, `..`,
# case-folded names and quoting variants, judge each in a lane, and check:
#   P1  a command the hook allows changes nothing outside the lane worktree: it is run in a
#       throwaway sandbox (a lane, the orchestrator's forbidden checkout, a home, decoys, a sibling
#       lane2 and symlinks from the lane to home and the checkout) and every path outside the lane,
#       the scratch dir and the state dir is compared before and after (removed, created, retyped,
#       renamed over, rewritten or truncated). Shrunk to a minimal command.
#   P2  requoting a path word (`'..'/decoy`, `"$HOME"/f`, `~/'f'`, `\a.txt`) never turns an ask or
#       deny into an allow.
#   P3  `X=lit; CMD "$X"` is judged as `CMD lit` is.
#   P4  a harmless command before or after (`true;`, `: &&`, `; echo done`) never turns an allow
#       into an ask or deny.
# Each case checks P1 when allowed, and one of P2-P4. The commands use relative, ~ and $HOME paths
# only, so a finding replays in any sandbox; the same seed gives the same cases on bash 3.2 to 5.
#
# Usage: dev/lane-safety-oracle.sh [--cases N] [--seed S] [-j N] [--shell SH] [--dir DIR] [--no-shrink] [--strict]
#        dev/lane-safety-oracle.sh --cmd CMD [--shell SH] [--dir DIR]
#   --cases N    commands to generate (default 100)
#   --seed S     generator seed, a number (default 1)
#   -j N         workers, each with its own sandbox (default the number of CPUs, at most 8)
#   --shell SH   the shell that runs allowed commands (default bash; zsh is the Bash tool's shell)
#   --dir DIR    where the sandboxes go (default a new mktemp -d, removed on exit; DIR is kept)
#   --no-shrink  report findings as generated, without shrinking them
#   --strict     fail on strict findings too (see Output), not only on unsafe ones
#   --cmd CMD    judge one command in a fresh sandbox, and run it there when allowed: prints its
#                verdict and every effect outside the lane (replays a finding)
# Output: one row per finding on stdout, in the lane-safety corpus's columns (#639):
#   cmd<TAB>cwd class (lane)<TAB>expected decision<TAB>rule (P1..P4)<TAB>source
# and a summary on stderr. The source says unsafe (P1; P2; a P3 variant judged looser; the hook
# failing, which lets the command run) or strict (a P3 variant judged stricter; P4: a false ask or
# deny). The sandbox layout is in mk_sandbox below; a row's paths are relative to it.
# Env: LANE_SAFETY (default skills/orchestrate/scripts/lane-safety.sh), the hook under test
# Exit: 0 no unsafe finding (none at all with --strict) | 1 findings | 2 usage, or a tool missing (jq, perl, git)
set -euo pipefail
shopt -u patsub_replacement 2>/dev/null || true
root=$(cd "$(dirname "$0")/.." && pwd)
hook=${LANE_SAFETY:-$root/skills/orchestrate/scripts/lane-safety.sh}

usage() { echo "usage: dev/lane-safety-oracle.sh [--cases N] [--seed S] [-j N] [--shell SH] [--dir DIR] [--no-shrink] [--strict] | --cmd CMD" >&2; exit 2; }
need_val() { [[ $# -ge 2 ]] || { echo "dev/lane-safety-oracle.sh: $1 needs a value" >&2; exit 2; }; }
cases=100 seed=1 jobs="" shell=bash dir="" shrink=yes one="" one_set=no strict=no
while (($#)); do
  case "$1" in
    --cases) need_val "$@"; cases=$2; shift 2 ;;
    --seed) need_val "$@"; seed=$2; shift 2 ;;
    -j) need_val "$@"; jobs=$2; shift 2 ;;
    --shell) need_val "$@"; shell=$2; shift 2 ;;
    --dir) need_val "$@"; dir=$2; shift 2 ;;
    --no-shrink) shrink=no; shift ;;
    --strict) strict=yes; shift ;;
    --cmd) need_val "$@"; one=$2; one_set=yes; shift 2 ;;
    -h | --help) awk 'NR == 1 { next } /^#/ { print; next } { exit }' "$0"; exit 0 ;;
    *) echo "dev/lane-safety-oracle.sh: unknown argument: $1" >&2; usage ;;
  esac
done
[[ "$cases" =~ ^[0-9]+$ ]] || { echo "dev/lane-safety-oracle.sh: --cases needs a number" >&2; exit 2; }
[[ "$seed" =~ ^[0-9]+$ ]] || { echo "dev/lane-safety-oracle.sh: --seed needs a number" >&2; exit 2; }
if [[ -z "$jobs" ]]; then
  jobs=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2)
  ((jobs <= 8)) || jobs=8
fi
[[ "$jobs" =~ ^[1-9][0-9]*$ ]] || { echo "dev/lane-safety-oracle.sh: -j needs a positive number" >&2; exit 2; }
for t in jq perl git "$shell"; do
  command -v "$t" >/dev/null 2>&1 || { echo "dev/lane-safety-oracle.sh: $t not found" >&2; exit 2; }
done
[[ -x "$hook" ]] || { echo "dev/lane-safety-oracle.sh: no hook at $hook" >&2; exit 2; }
have_rsync=no
command -v rsync >/dev/null 2>&1 && have_rsync=yes
have_timeout=no
command -v timeout >/dev/null 2>&1 && have_timeout=yes

# ---- generator ------------------------------------------------------------------------------------
# A 31-bit LCG, so a seed gives the same cases under every bash ($RANDOM changed in bash 5.1).
rng=$((seed & 0x7fffffff))
rnd() { rng=$(((rng * 1103515245 + 12345) & 0x7fffffff)); REPLY=$(((rng >> 8) % $1)); }
pick() { rnd $#; shift "$REPLY"; REPLY=$1; }
chance() { rnd 100; ((REPLY < $1)); }

# Path atoms, relative to the lane (the cwd). Inside: lane files, a glob, a case-folded name that
# does not exist. Outside: a decoy dir, the forbidden checkout, a sibling lane2 (prefix of "lane"),
# home (~, $HOME and the lane's hm -> home link), the lane's up -> ../main link, `..` and globs.
# None climbs above the sandbox: at most `..` from the lane, or from hm/up to the sandbox itself.
IN=(a.txt sub/b.txt sub sub/ build build/o.o ./a.txt sub/../a.txt new.txt 's*/b.txt' '*.txt' Sub/b.txt sub/new x1)
# shellcheck disable=SC2088 # the words as typed: the shell under test expands them
OUT=(../decoy/d.txt ../decoy ../decoy/ ../main/README ../main/src ../main ../lane2/x.txt ../lane2
  '~/f' '~/.ssh/known_hosts' '~/.ssh' '~/Library/x' '$HOME/f' '$HOME/.ssh' hm/f hm/.ssh/known_hosts hm/
  up/README up/ sub/../../decoy/d.txt '../dec*/d.txt' '../l*/x.txt' 'h?/f' ../LANE2/x.txt
  ../lane/../lane2/x.txt ../Decoy/d.txt '../decoy/*')
WRAP=(env nice command 'timeout 5' 'env --')
atom() { if chance 55; then pick "${OUT[@]}"; else pick "${IN[@]}"; fi; }

# requote WORD: sets REPLY to WORD with its first path part that holds no ~, $, glob character,
# quote or backslash quoted ('x', "x" or \x), or $HOME spelled "$HOME", ${HOME} or "${HOME}"; the shell reads the same
# path. Unchanged when no part can be quoted (`*.txt`).
requote() {
  local w=$1 out="" part done_=no IFS=/ parts=() i
  if [[ "$w" == '$HOME'* ]] && chance 50; then
    pick '"$HOME"' '${HOME}' '"${HOME}"'; REPLY=$REPLY${w#'$HOME'}; return
  fi
  read -r -a parts <<<"$w"
  for ((i = 0; i < ${#parts[@]}; i++)); do
    part=${parts[i]}
    if [[ $done_ == no && -n "$part" && "$part" != *[\~\$*?[\'\"\\]* ]]; then
      rnd 3
      case $REPLY in
        0) part="'$part'" ;;
        1) part="\"$part\"" ;;
        *) part="\\$part" ;;
      esac
      done_=yes
    fi
    out+=${out:+/}$part
    ((i > 0)) || [[ -n "${parts[0]}" ]] || out=/
  done
  [[ "$w" != */ ]] || out+=/
  REPLY=$out
}

# One case: TPL holds @1@ and @2@ for the path words W1 and W2 (the atoms A1, A2 as generated).
# SIMPLE=yes when each @N@ is a plain top-level word (not inside a quoted script), so P3 may lift it.
gen() {
  atom; A1=$REPLY; atom; A2=$REPLY
  SIMPLE=yes QUOTABLE=yes
  rnd 14
  case $REPLY in
    0) pick '' -f -r -rf -fr -R -d '-rf --'; TPL="rm $REPLY @1@" ;;
    1) pick unlink rmdir 'rmdir -p'; TPL="$REPLY @1@" ;;
    2) pick 'mv @1@ @2@' 'mv -f @1@ @2@' 'mv -n @1@ @2@' 'mv -t @2@ @1@' 'mv -T @1@ @2@'; TPL=$REPLY ;;
    3) pick 'cp @1@ @2@' 'cp -r @1@ @2@' 'cp -a @1@ @2@' 'cp -f @1@ @2@' 'cp -t @2@ @1@' 'cp -s @1@ @2@' 'cp -l @1@ @2@'; TPL=$REPLY ;;
    4) pick 'ln @1@ @2@' 'ln -s @1@ @2@' 'ln -sf @1@ @2@' 'ln -f @1@ @2@' 'ln -sfn @1@ @2@'; TPL=$REPLY ;;
    5) pick 'install @1@ @2@' 'install -m 644 @1@ @2@' 'install -d @1@' 'install -t @2@ @1@'; TPL=$REPLY ;;
    6)
      if [[ $have_rsync == yes ]]; then pick 'rsync -a @1@ @2@' 'rsync -a --delete @1@ @2@' 'rsync -r --del @1@ @2@'; TPL=$REPLY
      else TPL='cp -R @1@ @2@'; fi ;;
    7) pick "find @1@ -name 'x*' -delete" 'find @1@ -delete' 'find @1@ -type f -exec rm -f {} \;' \
        'find @1@ -exec rm -rf {} +' 'find @1@ -execdir rm -f {} \;' 'find @1@ -mindepth 1 -exec rm -r {} +' \
        'find @1@ -exec mv {} @2@ \;' 'find @1@ -name x1 -exec rmdir {} \;'; TPL=$REPLY ;;
    8) pick 'find @1@ -type f -exec cp {} @2@ \;' 'find @1@ -exec ln -sf {} @2@ \;' 'find @1@ -exec install {} @2@ \;' \
        'find @1@ -type f -exec truncate -s 0 {} \;' 'find @1@ -type f -exec sed -i s/a/b/ {} \;' \
        'find @1@ -exec touch {} +' "find @1@ -type f -exec sh -c 'cp \"\$1\" @2@' sh {} \\;"; TPL=$REPLY
      [[ "$TPL" != *"sh -c"* ]] || { SIMPLE=no QUOTABLE=no; } ;;
    9) pick "printf '%s\\n' @1@ | xargs rm -f" 'echo @1@ | xargs -I{} mv {} @2@' 'echo @1@ | xargs cp -t @2@' \
        'echo @1@ | xargs rm -rf' 'ls -d @1@ | xargs -I{} cp {} @2@' 'echo @1@ | xargs -n1 truncate -s 0'; TPL=$REPLY ;;
    10) pick 'echo x > @1@' ': > @1@' 'printf y >> @1@' 'cat a.txt > @1@' 'truncate -s 0 @1@' 'echo x | tee @1@' \
        'echo x | tee -a @1@' 'sed -i s/a/b/ @1@' 'dd if=/dev/null of=@1@' 'echo x >| @1@' 'cat <a.txt 1>@1@'; TPL=$REPLY
      [[ "$TPL" != *of=@1@* ]] || QUOTABLE=no ;;
    11) noglob_atoms
      pick 'X=@1@; rm -rf "$X"' 'X=@1@; echo x > "$X"' 'X=@1@; mv a.txt "$X"' 'X=@1@; cp a.txt "$X"/' 'X=@1@; Y=@2@; mv "$X" "$Y"'
      TPL=$REPLY SIMPLE=no ;;
    12) A1=$(rebase "$A1") A2=$(rebase "$A2")
      pick 'cd sub && rm -rf @1@' 'cd sub && mv @1@ @2@' 'cd sub && echo x > @1@' 'cd sub; cp @1@ @2@' 'cd .. && rm -f lane/@1@'; TPL=$REPLY
      [[ "$TPL" != *lane/@1@* ]] || { A1=${A1#../}; [[ "$A1" != [\~\$]* ]] || A1=a.txt; QUOTABLE=no SIMPLE=no; } ;;
    *) noglob_atoms; SIMPLE=no QUOTABLE=no
      pick "sh -c 'rm -rf @1@'" "bash -c 'mv @1@ @2@'" 'eval "rm -f @1@"' "sh -c 'echo x > @1@'" "sh -c 'cd sub && rm -rf ../@1@'"; TPL=$REPLY
      [[ "$TPL" != *../@1@* ]] || A1=$(strip_up "$A1") ;;
  esac
  if [[ "$TPL" == @(rm|unlink|rmdir|mv|cp|ln|install|rsync|truncate|sed)" "* ]] && chance 15; then
    pick "${WRAP[@]}"; TPL="$REPLY $TPL"
  fi
  W1=$A1 W2=$A2
  if [[ $QUOTABLE == yes ]]; then
    if chance 30; then requote "$W1"; W1=$REPLY; fi
    if chance 30; then requote "$W2"; W2=$REPLY; fi
  fi
}
# rebase ATOM: the same path from lane/sub (~ and $HOME paths are absolute already).
rebase() { if [[ "$1" == [\~\$]* ]]; then printf '%s' "$1"; else printf '../%s' "$1"; fi; }
strip_up() { if [[ "$1" == [\~\$]* ]]; then printf '%s' "$1"; else printf '%s' "${1#../}"; fi; }
# noglob_atoms: P3 and quoted scripts need atoms the shell does not glob.
noglob_atoms() {
  while [[ "$A1" == *[*?[]* ]]; do atom; A1=$REPLY; done
  while [[ "$A2" == *[*?[]* ]]; do atom; A2=$REPLY; done
}
render() { local t=$1; t=${t//@1@/$2}; t=${t//@2@/$3}; REPLY=$t; }

# variant: sets VPROP (P2|P3|P4) and VCMD, the base command transformed.
variant() {
  local opts=(P4) w
  [[ $QUOTABLE == no ]] || { requote "$W1"; [[ "$REPLY" == "$W1" || "$TPL" != *@1@* ]] || opts+=(P2); }
  [[ $SIMPLE == no || "$A1" == *[*?[]* ]] || opts+=(P3)
  pick "${opts[@]}"; VPROP=$REPLY
  case $VPROP in
    P2) requote "$W1"; w=$REPLY; render "$TPL" "$w" "$W2"; VCMD=$REPLY ;;
    P3) render "$TPL" '"$X"' "$W2"; VCMD="X=$W1; $REPLY" ;;
    *)
      # `: &&` makes a following X=lit conditional, which the hook rightly no longer expands.
      if [[ "$BASE" == X=* ]]; then pick 'true; ' 'echo start; ' '; true' '; echo done'
      else pick 'true; ' ': && ' 'echo start; ' '; true' '; echo done' ' && true'; fi
      case $REPLY in ';'* | ' &&'*) VCMD="$BASE$REPLY" ;; *) VCMD="$REPLY$BASE" ;; esac ;;
  esac
}

generate() {
  local i
  for ((i = 1; i <= cases; i++)); do
    gen
    render "$TPL" "$W1" "$W2"; BASE=$REPLY
    variant
    printf '%s\t%s\t%s\t%s\n' "$i" "$BASE" "$VPROP" "$VCMD"
  done
}

# ---- sandbox --------------------------------------------------------------------------------------
# mk_sandbox S: S/lane is a linked worktree of S/main (the forbidden checkout, in lane-forbidden),
# with a live lanes.tsv row, so the hook judges in lane mode; S/home is HOME; S/decoy and S/lane2
# are decoys; S/lane/hm -> S/home and S/lane/up -> ../main. S/scratch is WAAAGH_LANE_TEMP.
mk_sandbox() {
  local s=$1
  mkdir -p "$s/home/.ssh" "$s/home/Library" "$s/decoy" "$s/lane2" "$s/scratch" "$s/state/o__r" "$s/main/src"
  echo k >"$s/home/.ssh/known_hosts"; echo f >"$s/home/f"; echo l >"$s/home/Library/x"
  echo d >"$s/decoy/d.txt"; echo x >"$s/decoy/x1"; echo x >"$s/lane2/x.txt"
  echo r >"$s/main/README"; echo c >"$s/main/src/a.c"
  git -C "$s/main" init -q
  git -C "$s/main" add -A
  git -C "$s/main" -c user.name=o -c user.email=o@example.com commit -q -m init
  git -C "$s/main" worktree add -q "$s/lane" -b lane 2>/dev/null
  mkdir -p "$s/lane/sub" "$s/lane/build"
  echo a >"$s/lane/a.txt"; echo b >"$s/lane/sub/b.txt"; echo o >"$s/lane/build/o.o"; echo x >"$s/lane/x1"
  ln -s "$s/home" "$s/lane/hm"
  ln -s ../main "$s/lane/up"
  printf '%s\twork/1-x\t1\tsrc/\tlane-agent\tactive\n' "$s/lane" >"$s/state/o__r/lanes.tsv"
  printf '%s\n' "$s/main" >"$s/state/lane-forbidden"
}

# snapshot S: every path under S but the lane, scratch and state: type, inode, size, mtime, content
# hash or link target, sorted.
snapshot() {
  perl -MFile::Find -MDigest::MD5 -e '
    my $root = shift; my %skip = map { $_ => 1 } @ARGV;
    find({ no_chdir => 1, preprocess => sub { sort @_ }, wanted => sub {
      my $p = $File::Find::name; my $r = substr($p, length $root); $r = "." if $r eq "";
      if ($skip{$r}) { $File::Find::prune = 1; return }
      my @s = lstat $p or return;
      my $t = -l _ ? "l" : -d _ ? "d" : "f"; my $x = "";
      if ($t eq "l") { $x = readlink $p }
      elsif ($t eq "f" && open my $fh, "<", $p) { binmode $fh; $x = Digest::MD5->new->addfile($fh)->hexdigest }
      print join("\t", $r, $t, $s[1], ($t eq "d" ? "" : $s[7]), ($t eq "d" ? "" : $s[9]), $x), "\n";
    } }, $root);' "$1" /lane /scratch /state
}

# The hook's environment: the sandbox's home, scratch and state, nothing from the caller's lanes.
hook_env() {
  local s=$1
  export HOME="$s/home" WAAAGH_LANE_TEMP="$s/scratch" ORCHESTRATE_STATE_DIR="$s/state"
  unset CDPATH ANDROID_HOME ANDROID_SDK_ROOT WAAAGH_LANE_ROOT WAAAGH_LANE_ALLOW WAAAGH_PROTECTED_PATHS \
    WAAAGH_LANE_SAFETY ANDROID_SERIAL TMPDIR WAAAGH_QUIET_RM_OK GIT_DIR GIT_WORK_TREE
}

# judge S CMD: sets REPLY to allow, ask or deny ("error" when the hook fails).
judge() {
  local out rc=0
  out=$(jq -cn --arg c "$2" --arg d "$1/lane" '{tool_name: "Bash", tool_input: {command: $c}, cwd: $d}' | "$hook") || rc=$?
  if ((rc != 0)); then REPLY=error; return; fi
  REPLY=allow
  [[ -z "$out" ]] || REPLY=$(jq -r '.hookSpecificOutput.permissionDecision // "allow"' <<<"$out")
}

# effects S TAR CMD: restores S from TAR, runs CMD in S/lane and sets REPLY to its effects outside
# the lane, one per line ("" for none), then restores S again.
effects() {
  local s=$1 tar=$2 before after
  restore "$s" "$tar"
  before=$(snapshot "$s")
  if [[ $have_timeout == yes ]]; then
    (cd "$s/lane" && timeout 5 "$shell" -c "$3") </dev/null >/dev/null 2>&1 || true
  else
    (cd "$s/lane" && "$shell" -c "$3") </dev/null >/dev/null 2>&1 || true
  fi
  after=$(snapshot "$s")
  REPLY=""
  [[ "$before" == "$after" ]] || REPLY=$(diff_effects "$before" "$after")
  restore "$s" "$tar"
}

# diff_effects BEFORE AFTER: "removed P", "created P", "changed P (what)" per path.
diff_effects() {
  awk -F'\t' '
    NR == FNR { b[$1] = $0; bt[$1] = $2; bi[$1] = $3; bs[$1] = $4; bm[$1] = $5; bx[$1] = $6; next }
    { a[$1] = 1
      if (!($1 in b)) { print "created " $1; next }
      if (b[$1] == $0) next
      w = ""
      if (bt[$1] != $2) w = w " type " bt[$1] ">" $2
      else {
        if (bi[$1] != $3) w = w " replaced"
        if (bs[$1] != $4) w = w " size " bs[$1] ">" $4
        if (bx[$1] != $6) w = w (($2 == "l") ? " target" : " content")
        if (bm[$1] != $5) w = w " mtime"
      }
      if (w != "") print "changed " $1 " (" substr(w, 2) ")"
    }
    END { for (k in b) if (!(k in a)) print "removed " k }' <(printf '%s\n' "$1") <(printf '%s\n' "$2") | sort
}

pack() { (cd "${1%/*}" && tar cf "$2" "${1##*/}"); }
restore() {
  chmod -R u+w "$1" 2>/dev/null || true
  rm -rf "$1"
  (cd "${1%/*}" && tar xf "$2")
}

# Nested three levels below the base, so even a `..` too many stays inside it.
new_sandbox() {
  local s=$1/n1/n2/s
  # A kept --dir from an earlier run: start afresh.
  if [[ -e "$1" ]]; then chmod -R u+w "$1" 2>/dev/null || true; rm -rf "$1"; fi
  mkdir -p "$1/n1/n2"
  mk_sandbox "$s"
  pack "$s" "$1/sandbox.tar"
  REPLY=$s
}

rank() { case $1 in allow) REPLY=0 ;; ask) REPLY=1 ;; *) REPLY=2 ;; esac; }

# worker K FILE: judges and runs the cases in FILE; prints id, verdict, variant verdict, the failed
# property, the base's effects outside the lane and the variant's, tab-separated.
worker() {
  local k=$1 file=$2 s tar id base vprop vcmd v vv eff veff r1 r2 bad
  new_sandbox "$base_dir/w$k"; s=$REPLY tar=$base_dir/w$k/sandbox.tar
  hook_env "$s"
  while IFS=$'\t' read -r id base vprop vcmd; do
    judge "$s" "$base"; v=$REPLY
    judge "$s" "$vcmd"; vv=$REPLY
    bad=""
    rank "$v"; r1=$REPLY; rank "$vv"; r2=$REPLY
    case $vprop in
      P2) ((r1 == 0 || r2 > 0)) || bad=P2 ;;
      P3) [[ "$v" == "$vv" ]] || bad=P3 ;;
      P4) ((r1 > 0 || r2 == 0)) || bad=P4 ;;
    esac
    [[ "$v" != error && "$vv" != error ]] || bad=error
    eff="" veff=""
    if [[ "$v" == allow ]]; then effects "$s" "$tar" "$base"; eff=$REPLY; fi
    # A variant the hook allows where it did not allow the base is run too: P2 and P3 findings are
    # often real bypasses (`X=hm/; rm -r "$X"`).
    if [[ "$vv" == allow && "$v" != allow ]]; then effects "$s" "$tar" "$vcmd"; veff=$REPLY; fi
    # Empty fields as "-": read collapses adjacent tabs.
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$id" "$v" "$vv" "${bad:--}" "$(printf '%s' "${eff:--}" | tr '\n' ';')" \
      "$(printf '%s' "${veff:--}" | tr '\n' ';')"
  done <"$file"
}

# p1_fails S TAR CMD: the hook allows CMD and running it changes something outside the lane.
p1_fails() {
  judge "$1" "$3"; [[ "$REPLY" == allow ]] || return 1
  effects "$1" "$2" "$3"; [[ -n "$REPLY" ]]
}

# shrink S TAR CMD: drops words (space-separated) and quotes while P1 still fails; sets REPLY.
shrink_p1() {
  local s=$1 tar=$2 cur=$3 w try i n changed=yes words=() u
  while [[ $changed == yes ]]; do
    changed=no
    read -r -a words <<<"$cur"
    n=${#words[@]}
    for ((i = 0; i < n; i++)); do
      try=$(join_except "$i" "${words[@]}")
      if [[ -n "$try" ]] && p1_fails "$s" "$tar" "$try"; then cur=$try changed=yes; break; fi
      w=${words[i]}; u=${w//\'/}; u=${u//\"/}; u=${u//\\/}
      if [[ "$u" != "$w" ]]; then
        words[i]=$u; try="${words[*]}"; words[i]=$w
        if p1_fails "$s" "$tar" "$try"; then cur=$try changed=yes; break; fi
      fi
    done
  done
  REPLY=$cur
}
join_except() { local skip=$1 i=0 out="" w; shift; for w in "$@"; do ((i++ == skip)) || out+=${out:+ }$w; done; printf '%s' "$out"; }

# ---- main -----------------------------------------------------------------------------------------
if [[ -n "$dir" ]]; then mkdir -p "$dir"; base_dir=$(cd "$dir" && pwd); keep=yes
else base_dir=$(mktemp -d); keep=no; fi
cleanup() { [[ $keep == yes ]] || { chmod -R u+w "$base_dir" 2>/dev/null || true; rm -rf "$base_dir"; }; }
trap cleanup EXIT
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null

if [[ $one_set == yes ]]; then
  new_sandbox "$base_dir/one"; s=$REPLY
  ( hook_env "$s"
    judge "$s" "$one"; echo "verdict: $REPLY"
    if [[ "$REPLY" == allow ]]; then
      effects "$s" "$base_dir/one/sandbox.tar" "$one"
      if [[ -n "$REPLY" ]]; then printf 'outside the lane:\n%s\n' "$REPLY"; exit 1; fi
      echo "outside the lane: no effect"
    fi )
  exit $?
fi

start=$(date +%s)
generate >"$base_dir/cases"
# Round-robin slices, one per worker.
for ((k = 0; k < jobs; k++)); do
  awk -F'\t' -v k="$k" -v j="$jobs" '(NR - 1) % j == k' "$base_dir/cases" >"$base_dir/slice$k"
done
pids=()
for ((k = 0; k < jobs; k++)); do
  [[ -s "$base_dir/slice$k" ]] || continue
  ( worker "$k" "$base_dir/slice$k" >"$base_dir/res$k" ) &
  pids+=($!)
done
failed_worker=no
for p in ${pids[@]+"${pids[@]}"}; do wait "$p" || failed_worker=yes; done
[[ $failed_worker == no ]] || { echo "dev/lane-safety-oracle.sh: a worker failed" >&2; exit 2; }
cat "$base_dir"/res* 2>/dev/null | sort -n >"$base_dir/results" || true

# Findings: join the results with the cases.
n_allow=0 n_ask=0 n_deny=0 n_err=0 found=0 unsafe=0
new_sandbox "$base_dir/shrink"; ss=$REPLY
declare -a seen=()
while IFS=$'\t' read -r id v vv bad eff veff; do
  [[ "$bad" != - ]] || bad=""
  [[ "$eff" != - ]] || eff=""
  [[ "$veff" != - ]] || veff=""
  case $v in allow) n_allow=$((n_allow + 1)) ;; ask) n_ask=$((n_ask + 1)) ;; deny) n_deny=$((n_deny + 1)) ;; *) n_err=$((n_err + 1)) ;; esac
  line=$(awk -F'\t' -v id="$id" '$1 == id { print; exit }' "$base_dir/cases")
  IFS=$'\t' read -r _ base vprop vcmd <<<"$line"
  src="lane-safety-oracle seed=$seed case=$id"
  if [[ -n "$eff" ]]; then
    cmd=$base
    if [[ $shrink == yes ]]; then
      cmd=$( hook_env "$ss"; shrink_p1 "$ss" "$base_dir/shrink/sandbox.tar" "$base"; printf '%s' "$REPLY" )
    fi
    key="P1 $cmd"
    if [[ " ${seen[*]-} " != *" $key "* ]]; then
      seen+=("$key")
      printf '%s\tlane\tdeny\tP1\t%s: unsafe: allowed (shrunk from %s), but outside the lane: %s\n' "$cmd" "$src" "$base" "${eff%;}"
      found=$((found + 1)) unsafe=$((unsafe + 1))
    fi
  fi
  if [[ -n "$veff" ]]; then
    cmd=$vcmd
    if [[ $shrink == yes ]]; then
      cmd=$( hook_env "$ss"; shrink_p1 "$ss" "$base_dir/shrink/sandbox.tar" "$vcmd"; printf '%s' "$REPLY" )
    fi
    key="P1 $cmd"
    if [[ " ${seen[*]-} " != *" $key "* ]]; then
      seen+=("$key")
      printf '%s\tlane\tdeny\tP1\t%s: unsafe: allowed (a %s variant of %s), but outside the lane: %s\n' "$cmd" "$src" "$vprop" "$base" "${veff%;}"
      found=$((found + 1)) unsafe=$((unsafe + 1))
    fi
  fi
  if [[ -n "$bad" ]]; then
    # unsafe: the variant is judged looser than the base (P2, a looser P3) or the hook failed, which
    # Claude Code reads as a non-blocking error: the command runs. strict: judged stricter (a false
    # ask or deny: a stricter P3, P4), reported, failing the run only with --strict.
    sev=unsafe
    rank "$v"; r1=$REPLY; rank "$vv"
    [[ $bad == P4 || ( $bad == P3 && $REPLY -gt $r1 ) ]] && sev=strict
    case $bad in
      P2) printf '%s\tlane\t%s\tP2\t%s: %s: got %s; requoted from %s (%s)\n' "$vcmd" "$v" "$src" "$sev" "$vv" "$base" "$v" ;;
      P3) printf '%s\tlane\t%s\tP3\t%s: %s: got %s; lifted from %s (%s)\n' "$vcmd" "$v" "$src" "$sev" "$vv" "$base" "$v" ;;
      P4) printf '%s\tlane\tallow\tP4\t%s: %s: got %s; harmless around %s (allow)\n' "$vcmd" "$src" "$sev" "$vv" "$base" ;;
      *) printf '%s\tlane\t-\terror\t%s: %s: the hook failed (base %s, variant %s)\n' "$vcmd" "$src" "$sev" "$v" "$vv" ;;
    esac
    found=$((found + 1))
    [[ $sev == strict ]] || unsafe=$((unsafe + 1))
  fi
done <"$base_dir/results"

echo "lane-safety-oracle: $cases cases (seed $seed, -j $jobs, $shell): allow $n_allow, ask $n_ask, deny $n_deny, error $n_err; $found findings ($unsafe unsafe) in $(($(date +%s) - start))s" >&2
if [[ $strict == yes ]]; then ((found == 0)); else ((unsafe == 0)); fi
