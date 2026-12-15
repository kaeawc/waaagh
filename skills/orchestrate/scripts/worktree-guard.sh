#!/usr/bin/env bash
# PreToolUse(Bash) hook (#394): keep new worktrees out of Spotlight. Denies `git worktree add PATH`
# and `jj workspace add PATH` when PATH is not below a directory whose name ends in .noindex (which
# Spotlight skips), nor below the lane root (wt-root.sh path), nor in a temp dir, and names the
# path to use instead, as the lane-safety hook names the lane root. Wired by hooks/hooks.json.
#
# Usage: worktree-guard.sh < payload.json      (payload: {"tool_input":{"command"},"cwd"})
#   PATH is read as the shell would: quotes, `cd DIR` earlier in the command (a literal DIR), git's
#   -C DIR, ~ and $HOME; a path through a symlink counts where the link lands, so a
#   .claude/worktrees linked to .claude/worktrees.noindex (wt-root.sh migrate --dir) is fine.
#   Allowed besides: a path built by "$(wt-root.sh path NAME)", and $TMPDIR. $NAME or ${NAME}
#   (alone or before /...) is read as the literal an earlier `NAME=literal; ...` in the same command
#   set it to (#700), when the command is a plain list (no subshell, pipe into it, compound, comment,
#   here-document, substitution or arithmetic), NAME is not one the shell sets itself, nothing in
#   between names it, and every other simple command in it is one the hook knows sets no variable:
#   only assignments, true, :, mkdir, echo, printf (no -v), cd DIR, git [-C DIR] fetch, each with
#   plain literal words, and the worktree command itself. Anything else (eval, a keyword, a
#   redirection or $ before the command name ...) turns this off. A path built from any other
#   variable or substitution is denied: the hook cannot tell where it lands.
#   Temp dirs: $WAAAGH_LANE_TEMP (colon list), default /tmp:/private/tmp:/var/folders:$TMPDIR.
#   Active on macOS (Spotlight's host) unless WAAAGH_WORKTREE_GUARD=off; =on makes it active
#   everywhere. A payload without `worktree` or `workspace` followed by whitespace and, later, `add`
#   is passed at once, without reading JSON (the hook runs before every Bash call).
# Output: nothing (allow; the normal permission flow continues) or one hookSpecificOutput JSON
#   object with permissionDecision deny and the reason.
# Exit: 0 always (a malformed payload is allowed: lane-safety.sh judges it), 2 an unknown argument.
set -uo pipefail
case "${1:-}" in -h | --help) awk 'NR == 1 { next } /^#/ { print; next } { exit }' "$0"; exit 0 ;; esac
(($# == 0)) || { echo "worktree-guard.sh: unknown argument: $1 (usage: worktree-guard.sh < payload.json)" >&2; exit 2; }
# Read the payload first, whatever is decided: a hook that exits unread breaks its writer's pipe.
payload=""
IFS= read -r -d '' payload || true
case "${WAAAGH_WORKTREE_GUARD:-auto}" in
  off) exit 0 ;;
  on) ;;
  *) case "${OSTYPE:-}" in darwin*) ;; *) exit 0 ;; esac ;;
esac
# Only "worktree"/"workspace" then a space or a JSON escape (\t, \n) and later "add": a cwd such as
# ~/workspaces/app does not cost a jq call.
case "$payload" in *worktree[\ \\]*add* | *workspace[\ \\]*add*) ;; *) exit 0 ;; esac

# This script's directory with no subshell or dirname process (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
command -v jq >/dev/null 2>&1 || exit 0
# One jq: the cwd and the command, each ended by a NUL (a command may hold newlines).
cwd="" cmd=""
{ IFS= read -r -d '' cwd && IFS= read -r -d '' cmd; } < <(jq -j '((.cwd // "") | strings) + "\u0000" + ((.tool_input.command // "") | strings) + "\u0000"' <<<"$payload" 2>/dev/null)
[[ -n "$cmd" ]] || exit 0
[[ -n "$cwd" && -d "$cwd" ]] || cwd=$PWD

temps=${WAAAGH_LANE_TEMP:-/tmp:/private/tmp:/var/folders${TMPDIR:+:$TMPDIR}}
denies=""

# norm PATH: an absolute PATH with . and .. resolved lexically and no trailing /.
norm() {
  local IFS=/ part out=""
  # shellcheck disable=SC2086  # split on / on purpose
  set -f; set -- $1; set +f
  for part in "$@"; do
    case "$part" in "" | .) ;; ..) out=${out%/*} ;; *) out="$out/$part" ;; esac
  done
  printf '%s\n' "${out:-/}"
}
# physical PATH: PATH with its deepest existing ancestor resolved through symlinks.
physical() {
  local p=$1 rest=""
  while [[ "$p" != / && ! -d "$p" ]]; do rest="/${p##*/}$rest"; p=${p%/*}; [[ -n "$p" ]] || p=/; done
  p=$(cd "$p" 2>/dev/null && pwd -P) || p=$1
  printf '%s\n' "${p%/}$rest"
}
under() { [[ "$1" == "$2" || "$1" == "$2"/* ]]; }
noindexed() { case "/$1/" in */*.noindex/*) return 0 ;; esac; return 1; }
# allowed PATH: below a .noindex directory, the lane root or a temp dir, lexically or physically.
allowed() {
  local p=$1 ph t
  ph=$(physical "$p")
  noindexed "$p" || noindexed "$ph" && return 0
  [[ -n "$root" ]] && { under "$p" "$root" || under "$ph" "$root"; } && return 0
  local IFS=:
  for t in $temps; do
    [[ -n "$t" ]] || continue
    t=${t%/}
    under "$p" "$t" || under "$ph" "$t" && return 0
  done
  return 1
}
# lane_root DIR: set root to the lane root of DIR's repository (orch_worktree_home), once.
root="" root_done=no
lane_root() {
  [[ "$root_done" == no ]] || return 0
  root_done=yes
  # shellcheck source=_lib.sh
  root=$(source "$here/_lib.sh" >/dev/null 2>&1 && orch_worktree_home "$1" 2>/dev/null) || root=""
  [[ -z "$root" ]] || root=$(norm "$root")
}

# Variables this command sets to a plain literal (#700): var_names[k] holds var_vals[k]; an empty
# value is one no longer known. straight=no once the command holds anything the splitter below does
# not model; from then on no assignment is trusted.
var_names=() var_vals=() straight=yes prev_sep=""
re_name='^[A-Za-z_][A-Za-z0-9_]*$'
re_assign='^[A-Za-z_][A-Za-z0-9_]*\+?='
re_brace='^[A-Za-z_][A-Za-z0-9_]*\}'
# shell_set NAME: a name bash or zsh sets, reads specially or ties to something else.
shell_set() {
  case "$1" in
    REPLY | reply | MATCH | match | MBEGIN | MEND | mbegin | mend | OPTARG | OPTIND | OPTERR | PWD | OLDPWD | HOME | TMPDIR | IFS | _) return 0 ;;
    RANDOM | SRANDOM | SECONDS | EPOCHSECONDS | EPOCHREALTIME | LINENO | BASHPID | PPID | UID | EUID | GROUPS | HISTCMD | SHLVL) return 0 ;;
    BASH | BASH_* | FUNCNAME | DIRSTACK | PIPESTATUS | MAPFILE | COPROC* | READLINE_* | COMP_* | COLUMNS | LINES) return 0 ;;
    HOSTNAME | HOSTTYPE | OSTYPE | MACHTYPE | SHELLOPTS | BASHOPTS | ERRNO | TTYIDLE | TTY | ZSH_* | zsh_*) return 0 ;;
    argv | status | pipestatus | path | cdpath | fpath | manpath | psvar | mailpath) return 0 ;;
  esac
  return 1
}
# literal VALUE: a value that means the same quoted or not: no expansion, splitting, globbing or
# redirection. Only a plain path charset; letters spelled out, so no locale widens a range.
literal() {
  case "$1" in "" | =* | *[!abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._/@%+=:,-]*) return 1 ;; esac
  return 0
}
# off: forget every known value and trust no later assignment.
off() { var_names=() var_vals=(); straight=no; }
# remember NAME VALUE: NAME now holds VALUE ("" for unknown).
remember() {
  local k
  for ((k = 0; k < ${#var_names[@]}; k++)); do
    [[ "${var_names[k]}" == "$1" ]] && { var_vals[k]=$2; return 0; }
  done
  [[ -n "$2" ]] || return 0
  var_names+=("$1"); var_vals+=("$2")
}
# known RAW: RAW is $NAME or ${NAME}, alone or before /..., and NAME's literal is known; kval is
# RAW with it put in.
kval=""
known() {
  local raw=$1 name rest k
  case "$raw" in
    '${'*) name=${raw#??}; [[ "$name" =~ $re_brace ]] || return 1; rest=${name#*\}}; name=${name%%\}*} ;;
    '$'*) name=${raw#?}; name=${name%%/*}; rest=${raw#?"$name"} ;;
    *) return 1 ;;
  esac
  [[ "$name" =~ $re_name ]] || return 1
  case "$rest" in "" | /*) ;; *) return 1 ;; esac
  for ((k = 0; k < ${#var_names[@]}; k++)); do
    [[ "${var_names[k]}" == "$name" && -n "${var_vals[k]}" ]] && { kval=${var_vals[k]}$rest; return 0; }
  done
  return 1
}
# is_assign K: word K is an assignment with its NAME= unquoted; sets aname and aval.
aname="" aval=""
is_assign() {
  local w=${words[$1]} q=${wqs[$1]}
  [[ "$w" =~ $re_assign ]] || return 1
  aname=${w%%=*}; aval=${w#*=}
  ((q < 0 || q > ${#aname}))
}
# mentioned NAME: a word of this command names NAME other than to read it as $NAME or ${NAME...:
# it may set it (NAME=, read NAME, for NAME, printf -vNAME, unset NAME ...).
mentioned() {
  local k rest pre
  for ((k = 0; k < ${#words[@]}; k++)); do
    rest=${words[k]}
    while [[ "$rest" == *"$1"* ]]; do
      pre=${rest%%"$1"*}; rest=${rest#*"$1"}
      case "$rest" in [A-Za-z0-9_]*) continue ;; esac
      case "$pre" in *'$' | *'${') continue ;; esac
      return 0
    done
  done
  return 1
}
# safe K: the simple command whose name is word K is one known to set no variable (#700): a plain,
# unquoted name from a short list with plain literal words, or the worktree command analyze just
# judged. Anything else (a keyword, a precommand modifier, a redirection or $ as the name, eval,
# printf -v ...) is not: the list fails closed.
safe() {
  local k=$1 a
  local -a args=("${words[@]:k+1}")
  ((wqs[k] < 0)) || return 1
  if [[ "$wt_cmd" == yes ]]; then case "${words[k]}" in git | jj) return 0 ;; esac; fi
  for a in ${args[@]+"${args[@]}"}; do literal "$a" || return 1; done
  case "${words[k]}" in
    true | : | mkdir | echo) return 0 ;;
    printf) [[ "${args[0]:-}" != -* ]] ;;
    cd) ((${#args[@]} == 1)) ;;
    git) [[ "${args[0]:-}" == fetch || ("${args[0]:-}" == -C && "${args[2]:-}" == fetch) ]] ;;
    *) return 1 ;;
  esac
}
# track SEP: what one simple command (words, wqs), ended by SEP, does to the known variables. Only
# a command of nothing but assignments, run in this shell in sequence (after the start, ; & or a
# newline, before ; && a newline or the end), records them; one that is not safe forgets them all.
track() {
  local sep=$1 k all=yes seq=no
  case "$prev_sep" in "" | ';' | '&' | nl) case "$sep" in ';' | '&&' | nl | end) seq=yes ;; esac ;; esac
  for ((k = 0; k < ${#words[@]}; k++)); do
    is_assign "$k" && continue
    all=no
    safe "$k" || off
    break
  done
  for ((k = 0; k < ${#words[@]}; k++)); do
    case "${words[k]}" in
      *IFS* | *'['* | *']'* | command_not_found_handl* | precmd* | preexec* | chpwd* | periodic* | zshexit* | TRAP*) off ;;
    esac
  done
  if [[ "$all" == yes && "$straight" == yes && "$seq" == yes ]]; then
    for ((k = 0; k < ${#words[@]}; k++)); do
      is_assign "$k"
      if [[ "$aname" == *+ ]]; then remember "${aname%+}" ""
      elif shell_set "$aname"; then :
      elif literal "$aval"; then remember "$aname" "$aval"
      else remember "$aname" ""; fi
    done
    return 0
  fi
  for ((k = 0; k < ${#var_names[@]}; k++)); do
    [[ -n "${var_vals[k]}" ]] && mentioned "${var_names[k]}" && var_vals[k]=""
  done
  return 0
}

# judge KIND RAW BASE: one worktree path as written (RAW, with its quoting removed but $ kept)
# relative to BASE.
judge() {
  local kind=$1 raw=$2 base=$3 p name suggestion
  case "$raw" in
    *'$('*wt-root.sh*' path '*) return 0 ;;
    '$TMPDIR'/* | '${TMPDIR}'/*) return 0 ;;
    # With no HOME, ~ and $HOME stay unknown (judged as a variable below), never /.
    \~ | \~/*) p=${HOME:-'$HOME'}${raw#\~} ;;
    '$HOME'/* | '${HOME}'/*) p=${HOME:-'$HOME'}/${raw#*/} ;;
    *) p=$raw ;;
  esac
  name=${raw%/}
  known "$raw" && { p=$kval; name=${p%/}; }
  name=${name##*/}
  case "$name" in *'$'* | *'`'* | "" | . | ..) name="<lane>" ;; esac
  lane_root "$base"
  suggestion="${root:-~/worktrees.noindex/<repo>}/$name"
  case "$p" in
    *'$'* | *'`'*)
      denies="${denies:+$denies; }$kind $raw: the hook cannot tell where a path built from a variable lands; spell it out under the lane root ($suggestion, from \"\$(wt-root.sh path $name)\") or a temp dir"
      return ;;
  esac
  [[ "$p" == /* ]] || p=$base/$p
  p=$(norm "$p")
  allowed "$p" && return 0
  denies="${denies:+$denies; }$kind $p is outside a .noindex directory, so Spotlight indexes it (#394): create it under the lane root instead, $suggestion (wt-root.sh path $name), or in a temp dir; move existing trees with wt-root.sh migrate"
}

# analyze WORD...: one simple command.
analyze() {
  local base=$cwd
  while (($#)); do case "$1" in [A-Za-z_]*=* | env | command | nohup | time | exec | builtin) shift ;; *) break ;; esac; done
  (($#)) || return 0
  case "${1##*/}" in
    cd) [[ $# -ge 2 && "$2" != -* && "$2" != *'$'* ]] && { [[ "$2" == /* ]] && cwd=$(norm "$2") || cwd=$(norm "$cwd/$2"); }
      return 0 ;;
    git)
      shift
      while (($#)); do
        case "$1" in
          -C) [[ $# -ge 2 ]] || return 0; [[ "$2" == /* ]] && base=$(norm "$2") || base=$(norm "$base/$2"); shift 2 ;;
          -c | --git-dir | --work-tree | --namespace | --exec-path | --super-prefix | --config-env) shift 2 ;;
          -*) shift ;;
          *) break ;;
        esac
      done
      [[ "${1:-}" == worktree && "${2:-}" == add ]] || return 0
      wt_cmd=yes
      shift 2
      while (($#)); do
        case "$1" in
          --) shift; break ;;
          -b | -B | --reason) shift 2 ;;
          -*) shift ;;
          *) break ;;
        esac
      done
      (($#)) && judge "git worktree add" "$1" "$base"
      ;;
    jj)
      shift
      while (($#)); do
        case "$1" in
          -R | --repository | --config | --config-toml | --config-file | --at-op | --at-operation | --color) shift 2 ;;
          -*) shift ;;
          *) break ;;
        esac
      done
      [[ "${1:-}" == workspace && "${2:-}" == add ]] || return 0
      wt_cmd=yes
      shift 2
      while (($#)); do
        case "$1" in
          --) shift; break ;;
          --name | -r | --revision | --sparse-patterns | -m | --message) shift 2 ;;
          -*) shift ;;
          *) break ;;
        esac
      done
      (($#)) && judge "jj workspace add" "$1" "$base"
      ;;
  esac
  return 0
}

# Split the command into simple commands and words, as the shell would for these purposes: quotes
# removed (a quoted $ stays a $, so it is never mistaken for a literal path; one that expands nothing,
# quoted or escaped, becomes $\ so it is never read as $NAME either), separators ; & | ( ) and
# newlines end a command. Expansions are not performed. wqs[k] is where word k's first quote or
# escape starts (-1: none), so a quoted "NAME=..." is not taken for an assignment.
wt_cmd=no words=() wqs=() w="" inword=no i=0 n=${#cmd} q="" qstart=-1
# What the splitter does not model hides where an assignment runs: trust none (#700).
# $(( )) and $[ ] can assign by a computed name, and $( ), <( ) and >( ) run commands (#700).
case "$cmd" in *'#'* | *'<<'* | *'`'* | *"\$'"* | *'$('* | *'<('* | *'>('* | *'$['*) straight=no ;; esac
rest=$cmd
while [[ "$straight" == yes && "$rest" == *'${'* ]]; do
  rest=${rest#*'${'}
  [[ "$rest" =~ $re_brace ]] || straight=no
done
flush_word() { if [[ "$inword" == yes ]]; then words+=("$w"); wqs+=("$qstart"); w="" inword=no qstart=-1; fi; }
flush_cmd() {
  flush_word
  if ((${#words[@]})); then
    wt_cmd=no
    analyze "${words[@]}"
    track "$1"
  fi
  # A subshell, (( )) or a function definition: what it runs is not modelled (#700).
  case "$1" in '(' | ')') off ;; esac
  # A line that ends in && || or | continues on the next: it keeps that separator (#700).
  if ((${#words[@]})) || [[ "$1" != nl ]]; then prev_sep=$1; fi
  words=() wqs=()
}
quoted() { ((qstart >= 0)) || qstart=${#w}; }
# dollar: append the $ at i, as $ when a name, { or ( follows it, else as $\.
dollar() { case "${cmd:i+1:1}" in [A-Za-z_\{\(]) w+='$' ;; *) w+='$\' ;; esac; }
while ((i < n)); do
  c=${cmd:i:1}
  if [[ -n "$q" ]]; then
    if [[ "$c" == "$q" ]]; then q=""
    elif [[ "$q" == '"' && "$c" == \\ ]] && ((i + 1 < n)); then
      i=$((i + 1))
      if [[ "${cmd:i:1}" == '$' ]]; then w+='$\'; else w+=${cmd:i:1}; fi
    elif [[ "$q" == "'" && "$c" == '$' ]]; then w+='$\'
    elif [[ "$c" == '$' ]]; then
      [[ "${cmd:i+1:1}" == '(' ]] && straight=no
      dollar
    else w+=$c; fi
    i=$((i + 1)); continue
  fi
  case "$c" in
    "'" | '"') quoted; q=$c inword=yes ;;
    \\) i=$((i + 1))
      if [[ "${cmd:i:1}" != $'\n' ]]; then
        quoted
        if [[ "${cmd:i:1}" == '$' ]]; then w+='$\'; else w+=${cmd:i:1}; fi
        inword=yes
      fi ;;   # \<newline> continues the line
    ' ' | $'\t') flush_word ;;
    ';' | '&' | '|' | '(' | ')' | $'\n')
      sep=$c
      [[ "$c" == $'\n' ]] && sep='nl'
      case "$c${cmd:i+1:1}" in '&&' | '||' | ';;') sep=$c$c; i=$((i + 1)) ;; '|&') i=$((i + 1)) ;; esac
      flush_cmd "$sep" ;;
    '$')
      # Keep a substitution whole: $( ... ) up to its matching ), so its words are not commands here.
      if [[ "${cmd:i+1:1}" == '(' ]]; then
        depth=0 sub=""
        while ((i < n)); do
          c=${cmd:i:1}; sub+=$c
          [[ "$c" == '(' ]] && depth=$((depth + 1))
          [[ "$c" == ')' ]] && { depth=$((depth - 1)); ((depth == 0)) && break; }
          i=$((i + 1))
        done
        w+=$sub
        # Quotes or a case inside may end it elsewhere than this count does.
        case "$sub" in *[\'\"\\]* | *case*) straight=no ;; esac
      else dollar; fi
      inword=yes ;;
    *) w+=$c; inword=yes ;;
  esac
  i=$((i + 1))
done
flush_cmd end

[[ -n "$denies" ]] || exit 0
reason="worktree-guard: $denies. WAAAGH_WORKTREE_GUARD=off turns this check off."
reason=${reason//\\/\\\\}; reason=${reason//\"/\\\"}; reason=${reason//$'\n'/ }
printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"%s"}}\n' "$reason"
exit 0
