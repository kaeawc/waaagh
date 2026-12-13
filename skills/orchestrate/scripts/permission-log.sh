#!/usr/bin/env bash
# Measure permission requests (#701): which commands make Claude Code ask the owner, ranked, with
# allow rules suggested for the ones that only read. It only logs and never decides a request.
#
# Usage: permission-log.sh hook               (the PermissionRequest hook, hooks/hooks.json; stdin JSON)
#        permission-log.sh report [--top N]   (shapes ranked by count, read-only ones marked `ro`)
#        permission-log.sh suggest            (allow rules for the read-only shapes, as advice)
#
# hook: off unless WAAAGH_PERMISSION_LOG=on. Then it appends one line per request to
#   <state root>/permission-log/requests.tsv (<state root>: $ORCHESTRATE_STATE_DIR, else
#   ~/.claude/orchestrate; never the repository, nothing leaves the machine):
#     <ISO time, UTC> TAB <tool> TAB <shape>
#   For Bash the shape is each part's program, plus a subcommand for programs that take one (git,
#   gh with two levels, cargo, npm, jj, docker, ...), parts joined by " ; ". Never an argument,
#   path, value or text: a program is the basename of the first word after leading NAME=value
#   assignments, and every logged token must match [A-Za-z0-9._-] (a subcommand: [a-z][a-z0-9-]);
#   anything else logs as `?`. Parts are split by a small quote-aware scan of the first 4096
#   characters (at most 16 parts) at unquoted ; & | and newlines; with a heredoc (<<) only the
#   first line is read. A conservative first-word split, not lane-safety.sh's tokenizer (that is a
#   whole hook, not a library). Other tools log their tool name only. Without jq it logs nothing.
#   It always exits 0 and prints nothing, so Claude Code asks the owner as before. The log rotates
#   to requests.tsv.1 past 1 MB.
# report: requests counted, then count TAB ro|- TAB tool TAB shape, most frequent first; a compound
#   Bash request counts once per part. `ro` marks Bash shapes in this script's read-only list.
# suggest: count TAB rule (Bash(<shape>:*)) for the read-only shapes seen, most frequent first.
#   Advice only: it writes no settings; add what you want to permissions.allow yourself. Never an
#   interpreter, shell, task runner, env, xargs, sudo or gh api, whatever the list says. Non-Bash
#   tools are left out: a Read rule would read any path. A Bash rule matches any arguments, so
#   Bash(cat:*) reads any file you can.
# Env: WAAAGH_PERMISSION_LOG=on (the hook's opt-in), ORCHESTRATE_STATE_DIR, ORCHESTRATE_NOW (clock, tests).
# Exit: 0; the hook always 0; 2 a usage error.
set -uo pipefail

usage() { echo "Usage: permission-log.sh hook|report [--top N]|suggest" >&2; exit 2; }

dir=${ORCHESTRATE_STATE_DIR:-${HOME:-/nonexistent}/.claude/orchestrate}/permission-log
log=$dir/requests.tsv
max_bytes=1048576

# Programs whose next word is a subcommand worth logging. gh logs two levels (gh pr view).
sub_progs=" git gh cargo npm pnpm yarn bun jj docker kubectl brew go rustup pip pip3 uv gem bundle gcloud aws terraform swift "

# Read-only shapes: a whole program, or "program subcommand".
ro_shapes=" ls pwd cat head tail wc grep rg which file stat du df diff cmp tree date whoami uname basename dirname realpath readlink
  git_status git_log git_diff git_show git_rev-parse git_ls-files git_blame git_describe git_merge-base git_cat-file git_shortlog
  gh_pr_view gh_pr_list gh_pr_diff gh_pr_checks gh_pr_status gh_issue_view gh_issue_list gh_issue_status gh_run_view gh_run_list
  gh_repo_view gh_release_view gh_release_list gh_search_issues gh_search_prs gh_search_repos gh_search_code gh_search_commits
  jj_status jj_log jj_diff jj_show npm_ls npm_view docker_ps docker_images docker_logs docker_inspect
  kubectl_get kubectl_describe kubectl_logs brew_list brew_info cargo_tree "
ro_shapes=${ro_shapes//$'\n'/ }

# Never suggested, whatever ro_shapes says: each would allow running anything.
never=" bash sh zsh dash fish ksh csh tcsh python python3 node deno ruby perl php lua osascript awk
  env xargs sudo doas exec eval command nohup time nice timeout watch make just rake task npx bunx gradle gradlew mvn
  gh_api "
never=${never//$'\n'/ }

# word_ok W: W is a token we may log.
word_ok() { [[ ${#1} -le 64 && "$1" =~ ^[A-Za-z0-9._-]+$ ]]; }

# part_shape TEXT: the shape of one simple command.
part_shape() {
  local -a w
  local i=0 prog sub sub2
  read -r -a w <<<"$1" || true
  while ((i < ${#w[@]})) && [[ "${w[i]}" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; do
    # An assignment whose value is quoted or expanded may span words: give up rather than guess.
    [[ "${w[i]}" != *[\"\'\\\$\`]* ]] || { printf '?'; return; }
    i=$((i + 1))
  done
  ((i < ${#w[@]})) || { printf '?'; return; }
  prog=${w[i]##*/}
  word_ok "$prog" || { printf '?'; return; }
  i=$((i + 1))
  if [[ "$sub_progs" == *" $prog "* ]]; then
    if [[ "$prog" == git ]]; then
      # git's global options come before the subcommand: -C DIR, -c K=V, --x and --x=y.
      while ((i < ${#w[@]})); do
        case "${w[i]}" in
          -C | -c) i=$((i + 2)) ;;
          --*) i=$((i + 1)) ;;
          *) break ;;
        esac
      done
    fi
    sub=${w[i]:-}
    if [[ -z "$sub" ]]; then
      printf '%s' "$prog"
    elif [[ ${#sub} -le 24 && "$sub" =~ ^[a-z][a-z0-9-]*$ ]]; then
      sub2=${w[i + 1]:-}
      if [[ "$prog" == gh && "$sub" != api && ${#sub2} -le 24 && "$sub2" =~ ^[a-z][a-z0-9-]*$ ]]; then
        printf '%s %s %s' "$prog" "$sub" "$sub2"
      else
        printf '%s %s' "$prog" "$sub"
      fi
    else
      printf '%s ?' "$prog"
    fi
  else
    printf '%s' "$prog"
  fi
}

# bash_shape CMD: the parts' shapes joined by " ; ".
bash_shape() {
  local s=${1:0:4096} out="" part="" c q="" n=0 i
  # end_part: end the current part (an empty one is skipped).
  end_part() {
    if [[ -n "${part//[[:space:]]/}" ]] && ((n < 16)); then
      n=$((n + 1))
      out+="${out:+ ; }$(part_shape "$part")"
    fi
    part=""
  }
  [[ "$s" != *"<<"* ]] || s=${s%%$'\n'*}
  for ((i = 0; i < ${#s}; i++)); do
    c=${s:i:1}
    if [[ -n "$q" ]]; then
      [[ "$q" == '"' && "$c" == \\ ]] && { part+=$c${s:i+1:1}; i=$((i + 1)); continue; }
      [[ "$c" == "$q" ]] && q=""
      part+=$c
      continue
    fi
    case "$c" in
      \\) part+=$c${s:i+1:1}; i=$((i + 1)) ;;
      \" | \') q=$c; part+=$c ;;
      \&) if [[ i -gt 0 && "${s:i-1:1}" == [\<\>] || "${s:i+1:1}" == \> ]]; then part+=$c; else end_part; fi ;;
      \; | \| | $'\n') end_part ;;
      *) part+=$c ;;
    esac
  done
  end_part
  printf '%s' "${out:-?}"
}

hook() {
  [[ "${WAAAGH_PERMISSION_LOG:-off}" == on ]] || return 0
  umask 077
  command -v jq >/dev/null 2>&1 || return 0
  local tool="" cmd="" shape now ts
  {
    IFS= read -r -d '' tool
    IFS= read -r -d '' cmd
  } < <(jq -j '(.tool_name // "" | tostring), "\u0000", (.tool_input.command // "" | tostring | .[0:4096]), "\u0000"' 2>/dev/null)
  [[ -n "$tool" ]] || return 0
  if [[ "$tool" == Bash ]]; then
    shape=$(bash_shape "$cmd")
  elif word_ok "$tool"; then
    shape=$tool
  else
    tool="?" shape="?"
  fi
  now=${ORCHESTRATE_NOW:-${EPOCHSECONDS:-}}
  [[ "$now" =~ ^[0-9]+$ ]] || now=$(date +%s)
  TZ=UTC0 printf -v ts '%(%Y-%m-%dT%H:%M:%SZ)T' "$now"
  mkdir -p "$dir" 2>/dev/null || return 0
  if [[ -f "$log" ]] && (($(wc -c <"$log") > max_bytes)); then mv -f "$log" "$log.1" 2>/dev/null; fi
  printf '%s\t%s\t%s\n' "$ts" "$tool" "$shape" >>"$log" 2>/dev/null
  return 0
}

# ranked: count TAB tool TAB shape, one row per part, most frequent first (ties by shape).
ranked() {
  local f files=()
  for f in "$log.1" "$log"; do [[ -f "$f" ]] && files+=("$f"); done
  ((${#files[@]})) || return 0
  awk -F '\t' 'NF >= 3 { n = split($3, p, / ; /); for (i = 1; i <= n; i++) c[$2 "\t" p[i]]++ }
    END { for (k in c) print c[k] "\t" k }' "${files[@]}" | LC_ALL=C sort -t $'\t' -k1,1nr -k3,3 -k2,2
}

# is_ro TOOL SHAPE / is_never SHAPE
key() { local k=${1// /_}; printf '%s' "$k"; }
is_ro() { [[ "$1" == Bash && "$ro_shapes" == *" $(key "$2") "* ]]; }
is_never() {
  local prog=${1%% *} k
  k=$(key "$1")
  [[ "$never" == *" $prog "* || "$never" == *" ${k%_*} "* || "$never" == *" $k "* ]]
}

report() {
  local top=0 total=0 count tool shape mark rows=0 f
  while (($#)); do
    case "$1" in
      --top) [[ "${2:-}" =~ ^[0-9]+$ ]] || usage; top=$2; shift 2 ;;
      *) echo "permission-log.sh: unknown argument: $1" >&2; usage ;;
    esac
  done
  for f in "$log.1" "$log"; do [[ -f "$f" ]] && total=$((total + $(wc -l <"$f"))); done
  echo "requests=$total log=$log"
  while IFS=$'\t' read -r count tool shape; do
    rows=$((rows + 1))
    ((top == 0 || rows <= top)) || break
    mark=-
    is_ro "$tool" "$shape" && mark=ro
    printf '%s\t%s\t%s\t%s\n' "$count" "$mark" "$tool" "$shape"
  done < <(ranked)
}

suggest() {
  (($# == 0)) || { echo "permission-log.sh: suggest takes no arguments" >&2; usage; }
  local count tool shape
  echo "# Advice only: nothing was written. Add the rules you want to permissions.allow yourself."
  echo "# A rule matches any arguments: Bash(cat:*) reads any file you can."
  while IFS=$'\t' read -r count tool shape; do
    is_ro "$tool" "$shape" || continue
    is_never "$shape" && continue
    printf '%s\tBash(%s:*)\n' "$count" "$shape"
  done < <(ranked)
}

case "${1:-}" in
  -h | --help) awk 'NR == 1 { next } /^#/ { print; next } { exit }' "$0"; exit 0 ;;
  hook) shift; (($# == 0)) || usage; hook; exit 0 ;;
  report) shift; report "$@" ;;
  suggest) shift; suggest "$@" ;;
  "") usage ;;
  *) echo "permission-log.sh: unknown command: $1" >&2; usage ;;
esac
