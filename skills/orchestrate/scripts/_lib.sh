#!/usr/bin/env bash
# Shared helpers for the orchestrate scripts. Source, do not execute.
# Env: ORCHESTRATE_STATE_DIR (default ~/.claude/orchestrate), ORCHESTRATE_AUTHOR (default: the
# authenticated gh user, cached an hour: ORCHESTRATE_AUTHOR_TTL), ORCHESTRATE_NOW (epoch seconds; tests only), ORCHESTRATE_GH_BUDGET=1
# (pace every gh call through gh-budget.sh; see orch_gh_priority below), ORCHESTRATE_GH_API
# (auto|rest|graphql; see orch_gh_api below), SPECTRA (the spectra binary; see orch_spectra_require below),
# ORCHESTRATE_APP_LOGIN (the GitHub App's bot login; see orch_app_login_into below).

orch_now() { local _orch_t; orch_now_into _orch_t; echo "$_orch_t"; }
# orch_now_into VAR: VAR=$(orch_now) with no subshell. The *_into helpers here set a variable instead
# of printing: a script start or a hot loop pays one fork per $(...) of a helper that needs none (#112).
orch_now_into() { printf -v "$1" '%s' "${ORCHESTRATE_NOW:-${EPOCHSECONDS:-$(date +%s)}}"; }   # EPOCHSECONDS: bash 5

# orch_usage -> the running script's header, its -h text: the comment block after the shebang, up to
# the first line that is not a comment (the rule cli-contract.bats checks). No line range to bump
# when the header grows (#184). Scripts that print usage before sourcing this file inline the awk.
orch_usage() { awk 'NR == 1 { next } /^#/ { print; next } { exit }' "$0"; }

# This file's directory, without a dirname process per call (#112).
case "${BASH_SOURCE[0]}" in */*) _orch_lib_dir=${BASH_SOURCE[0]%/*} ;; *) _orch_lib_dir=. ;; esac

# orch_run NAME ARGS...: run the sibling script NAME (hold.sh, pr-merge.sh, ...) with ARGS and
# return its exit code. NAME is looked up in ORCHESTRATE_SCRIPTS_DIR first (tests only; unset by
# default), then in this file's directory, the real tree (#233). A test points the variable at a
# directory holding only the stubs it needs (a failing hold.sh, a pr-merge.sh with a fixed exit
# code): every other NAME still runs from the real tree, so bashcov credits it, where a copy of
# the tree is credited nothing. The helpers below, and the scripts whose siblings tests stub
# (merge-queue.sh, pr-merge.sh, issue-candidates.sh, triage-tick.sh), call their siblings through it.
orch_script_path() {
  local f="$_orch_lib_dir/$1"
  [[ -z "${ORCHESTRATE_SCRIPTS_DIR:-}" || ! -x "$ORCHESTRATE_SCRIPTS_DIR/$1" ]] || f="$ORCHESTRATE_SCRIPTS_DIR/$1"
  echo "$f"
}
orch_run() {
  local f
  f=$(orch_script_path "$1")
  shift
  "$f" "$@"
}

# orch_timeout SECONDS CMD ARGS...: run the external command CMD, stopping it (SIGTERM) after
# SECONDS together with everything it started; exit 124 then, else CMD's own status. A bash
# watchdog, so no timeout(1) or perl is needed. The descendants are found from a `ps` snapshot of
# the process tree under CMD's PID (a process group would need job control), so only processes
# descended from the one started here are signalled. CMD must be a program, not a shell function.
# Output goes where the caller sends it.
orch_timeout() {
  local secs=$1 pid wd rc=0 wdrc
  shift
  "$@" &
  pid=$!
  # The watchdog runs its sleep as a child it waits on, with a TERM trap that kills and reaps that
  # sleep: `kill "$wd"` below would otherwise leave the sleep orphaned for the full SECONDS (#476).
  # A TERM between `sleep &` and `s=$!` finds `s` empty but `$!` already the sleep's PID; before
  # the sleep starts, the subshell's `$!` is still the parent's, the command's PID, which is never
  # signalled from here. Once the sleep is reaped the trap only exits, so it never signals a PID
  # that may have been reused. The parent stops the watchdog with its whole tree: on bash 3.2 a
  # TERM landing just before `wait` blocks is not run until the wait ends, which would otherwise
  # stall the caller for the full SECONDS.
  {
    s=""
    trap '[ -n "$s" ] || s=$!; [ "$s" = "$pid" ] || { kill "$s" || :; wait "$s"; } 2>/dev/null; exit 0' TERM
    sleep "$secs" &
    s=$!
    wait "$s"
    # Fired: ignore the parent's stop request so the kill below finishes, and exit 124 to say so.
    trap '' TERM
    # CMD already ended on its own just before the limit: its own status stands (#585 review).
    kill -0 "$pid" 2>/dev/null || exit 0
    _orch_kill_tree "$pid"
    exit 124
  } >/dev/null 2>&1 &
  wd=$!
  wait "$pid" 2>/dev/null || rc=$?
  _orch_kill_tree "$wd"
  # The watchdog's status is the record of the timeout: CMD's own status is not, because a child
  # of CMD that dies first (ssh under git) can make CMD exit 128 before its own SIGTERM lands (#585).
  wdrc=0
  wait "$wd" 2>/dev/null || wdrc=$?
  if ((rc == 143 || (wdrc == 124 && rc != 0))); then return 124; fi
  return "$rc"
}
# _orch_kill_tree PID: SIGTERM PID and all its descendants (root last, so none is reparented first).
_orch_kill_tree() {
  local all
  all=$(ps -A -o pid= -o ppid= 2>/dev/null | awk -v r="$1" '
    { par[$1] = $2 }
    END { seen[r] = 1; do { c = 0; for (i in par) if (!(i in seen) && (par[i] in seen)) { seen[i] = 1; c = 1 } } while (c)
          for (i in seen) if (i != r) print i; print r }') || all=$1
  # shellcheck disable=SC2086  # one PID per word
  kill -TERM $all 2>/dev/null || true
}

# orch_repo [OWNER/REPO] -> OWNER/REPO (falls back to the checkout's repository). A checkout with
# exactly one remote, on github.com, and no `gh repo set-default` choice is read from git with no
# API call; anything else (several remotes, a chosen default, another host) is left to gh, which
# knows how to pick among remotes.
orch_repo() {
  if [[ -n "${1:-}" ]]; then echo "$1"; return; fi
  local urls slug
  if urls=$(git config --get-regexp '^remote\..*\.url$' 2>/dev/null) && [[ -n "$urls" && "$urls" != *$'\n'* ]] &&
    ! git config --get-regexp '^remote\..*\.gh-resolved$' >/dev/null 2>&1; then
    _orch_url_slug_into slug "${urls#* }"
    if [[ "$slug" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then echo "$slug"; return; fi
  fi
  gh repo view --json nameWithOwner | jq -r .nameWithOwner
}
# orch_repo_into VAR [OWNER/REPO]: VAR=$(orch_repo OWNER/REPO), with no subshell when OWNER/REPO is
# given and echo would print it unchanged (no leading -, no trailing newline). Returns orch_repo's
# status when it has to run it.
orch_repo_into() {
  case "${2:-}" in
    "" | -* | *$'\n') local _orch_r; _orch_r=$(orch_repo "${2:-}") || return; printf -v "$1" '%s' "$_orch_r" ;;
    *) printf -v "$1" '%s' "$2" ;;
  esac
}

# orch_author -> the login whose PRs this orchestrator may drive: ORCHESTRATE_AUTHOR, else the
# authenticated gh user. The `gh api user` answer is cached in <state root>/.author (one line:
# written-at epoch, host, account key, login) and reused for ORCHESTRATE_AUTHOR_TTL seconds
# (default 3600; 0 = always ask) while the host (GH_HOST, default github.com) and the account key
# match. The key is read offline, not from `gh auth status` (which validates over the network):
# the active user in gh's hosts.yml plus a checksum of GH_TOKEN/GITHUB_TOKEN, so `gh auth switch`
# or a different token misses the cache; any other account change waits out the TTL. A failed
# lookup is never cached.
orch_author() {
  if [[ -n "${ORCHESTRATE_AUTHOR:-}" ]]; then echo "$ORCHESTRATE_AUTHOR"; return; fi
  local root host="${GH_HOST:-github.com}"
  orch_state_root_into root
  local ttl="${ORCHESTRATE_AUTHOR_TTL:-3600}" now key login t h k l sum
  local cache="$root/.author" hosts="${GH_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/gh}/hosts.yml"
  orch_now_into now
  key=$(awk -v h="$host:" '$0 == h { in_host = 1; next } /^[^ ]/ { in_host = 0 }
    in_host && $1 == "user:" { print $2 }' "$hosts" 2>/dev/null) || key=""
  # No token: the checksum of empty input is a constant (POSIX cksum: "4294967295 0"), so no pipeline.
  sum=4294967295.0
  [[ -z "${GH_TOKEN:-${GITHUB_TOKEN:-}}" ]] || sum=$(printf '%s' "${GH_TOKEN:-${GITHUB_TOKEN:-}}" | cksum | tr ' ' .)
  key="${key:--}/$sum"
  if [[ "$ttl" =~ ^[0-9]+$ ]] && ((ttl > 0)) && read -r t h k l 2>/dev/null <"$cache" &&
    [[ "$t" =~ ^[0-9]+$ && "$h" == "$host" && "$k" == "$key" && -n "$l" ]] && ((now - t < ttl)); then
    echo "$l"
    return
  fi
  login=$(gh api user | jq -r .login) || return 1
  [[ -n "$login" && "$login" != null ]] || return 1
  if mkdir -p "$root" 2>/dev/null && printf '%s %s %s %s\n' "$now" "$host" "$key" "$login" >"$cache.tmp.$$" 2>/dev/null; then
    mv "$cache.tmp.$$" "$cache" 2>/dev/null || rm -f "$cache.tmp.$$"
  fi
  echo "$login"
}

# orch_app_login_into VAR OWNER/REPO: VAR = the login of the GitHub App that acts for OWNER/REPO
# (its orchestrate/review statuses and its "Blocked by" comments count). ORCHESTRATE_APP_LOGIN when
# set; else tinkworks-bot[bot] for a repository the tinkworks organization owns (any case: the org's
# one App, installed on all its repositories), else waaagh-bot[bot] (the owner's App on personal
# repositories). The one place the scripts spell those logins.
orch_app_login_into() {
  local _orch_o=${2:-}; _orch_o=${_orch_o%%/*}
  if [[ -n "${ORCHESTRATE_APP_LOGIN:-}" ]]; then printf -v "$1" '%s' "$ORCHESTRATE_APP_LOGIN"
  elif [[ "$_orch_o" == [Tt][Ii][Nn][Kk][Ww][Oo][Rr][Kk][Ss] ]]; then printf -v "$1" '%s' 'tinkworks-bot[bot]'
  else printf -v "$1" '%s' 'waaagh-bot[bot]'; fi
}

# orch_state_root -> the root of all durable campaign state: ORCHESTRATE_STATE_DIR, default ~/.claude/orchestrate.
# The one place that default is spelled (#304).
orch_state_root() { local _orch_sr; orch_state_root_into _orch_sr; echo "$_orch_sr"; }
orch_state_root_into() { printf -v "$1" '%s' "${ORCHESTRATE_STATE_DIR:-$HOME/.claude/orchestrate}"; }   # VAR=$(orch_state_root)

# orch_advisory_checks OWNER/REPO: the repository's advisory checks, one name per line from
# <state dir>/advisory-checks (#412). Blank lines and lines whose first non-blank character is #
# are skipped; a name keeps any # inside it ("C# build"). Read only by callers that ask for it
# (pr-ready.sh and pr-merge.sh --advisory-file), as --ignore-check names.
orch_advisory_checks() {
  local f
  f="$(orch_state_root)/${1//\//__}/advisory-checks"
  [[ -f "$f" ]] || return 0
  sed -e 's/\r$//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' "$f" | grep -v -e '^$' -e '^#' || true
}

# orch_state_dir OWNER/REPO -> the repo's durable campaign directory (created on demand).
orch_state_dir() { local _orch_sd; orch_state_dir_into _orch_sd "$1"; echo "$_orch_sd"; }
# orch_state_dir_into VAR OWNER/REPO: VAR=$(orch_state_dir OWNER/REPO) with no subshell. Like it, a
# failed mkdir is reported on stderr and is not an error.
# One dir per repository, not per name (#667): a transferred or renamed repository answers to two
# names, and each name would otherwise split the campaign. A dir may hold `repo-id` (the GitHub
# repository id). An existing dir is returned with no gh call; a name linked to another dir
# (OLD__NAME, a relative symlink in the state root) returns the dir it links to. Only when a new
# dir would be made, and the state root already holds another OWNER__REPO dir, is the id read once
# (gh-read.sh, `gh api repos/OWNER/REPO`); a sibling without `repo-id` whose REPO part is the same
# (a transfer) has its id read and pinned too. A sibling with that id is used: the new name becomes
# a symlink to it and one line on stderr says so. Otherwise the dir is made and the id pinned. A
# failed lookup (offline, auth, rate limit) makes the dir as before, with no `repo-id`. A dir made
# without one is pinned later by orch_default_branch, from the answer it reads anyway. Two dirs
# with one id are reported once on stderr (marker <state root>/.repo-id-dup-<id>). A name whose link
# dangles (its dir was removed) loses the link, with one line on stderr, and is made or linked anew.
# ORCHESTRATE_REPO_ID_LOOKUP=off skips the id read (as if it failed); the test helper sets it, so no
# suite reaches GitHub through it.
orch_state_dir_into() {
  local _orch_sdr _orch_sdn _orch_sdl
  orch_state_root_into _orch_sdr
  _orch_sdn=${2//\//__}
  if [[ -d "$_orch_sdr/$_orch_sdn" ]]; then
    if [[ -L "$_orch_sdr/$_orch_sdn" ]] && _orch_sdl=$(readlink "$_orch_sdr/$_orch_sdn") && [[ "$_orch_sdl" != */* ]]; then
      _orch_sdn=$_orch_sdl
    fi
    printf -v "$1" '%s' "$_orch_sdr/$_orch_sdn"
    return 0
  fi
  _orch_state_dir_create "$1" "$_orch_sdr" "$_orch_sdn" "$2"
}
# _orch_state_dir_create VAR ROOT NAME OWNER/REPO: orch_state_dir_into's path for a dir that is not there yet.
_orch_state_dir_create() {
  local _orch_root=$2 _orch_name=$3 _orch_slug=$4 _orch_id="" _orch_d _orch_b _orch_sid _orch_hit="" _orch_hits=0 _orch_any=no _orch_made=yes _orch_l=""
  if [[ -L "$_orch_root/$_orch_name" && ! -e "$_orch_root/$_orch_name" ]]; then
    _orch_l=$(readlink "$_orch_root/$_orch_name" 2>/dev/null) || _orch_l=""
    # Only an alias this code made (a bare sibling name) is ours to remove. A link elsewhere, such
    # as one to an unmounted volume, stays: fresh state there would split the campaign later.
    if [[ -z "$_orch_l" || "$_orch_l" == */* ]]; then
      echo "orch_state_dir: $_orch_root/$_orch_name links to ${_orch_l:-?}, which is missing: left as is" >&2
      printf -v "$1" '%s' "$_orch_root/$_orch_name"
      return 0
    fi
    if [[ -L "$_orch_root/$_orch_name" && ! -e "$_orch_root/$_orch_name" ]] && rm -f "$_orch_root/$_orch_name" 2>/dev/null; then
      echo "orch_state_dir: $_orch_root/$_orch_name linked to $_orch_l, which is gone: removed the link" >&2
    fi
  fi
  if [[ "$_orch_slug" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then
    for _orch_d in "$_orch_root"/*__*; do
      if [[ -d "$_orch_d" && ! -L "$_orch_d" ]]; then _orch_any=yes; break; fi
    done
  fi
  if [[ "$_orch_any" == yes ]] && _orch_id=$(_orch_repo_id_lookup "$_orch_slug"); then
    for _orch_d in "$_orch_root"/*__*; do
      [[ -d "$_orch_d" && ! -L "$_orch_d" ]] || continue
      _orch_b=${_orch_d##*/} _orch_sid=""
      read -r _orch_sid 2>/dev/null <"$_orch_d/repo-id" || true
      if [[ -z "$_orch_sid" && "${_orch_b#*__}" == "${_orch_slug#*/}" ]] &&
        _orch_sid=$(_orch_repo_id_lookup "${_orch_b%%__*}/${_orch_b#*__}"); then
        _orch_repo_id_pin "$_orch_root" "$_orch_d" "$_orch_sid"
      fi
      if [[ "$_orch_sid" == "$_orch_id" ]]; then
        _orch_hits=$((_orch_hits + 1))
        [[ -n "$_orch_hit" ]] || _orch_hit=$_orch_b
      fi
    done
    ((_orch_hits < 2)) || _orch_repo_id_dup_warn "$_orch_root" "$_orch_id"
    if [[ -n "$_orch_hit" ]]; then
      # -n: a link made meanwhile under the name is not followed. A dir made meanwhile still is
      # (no -T on BSD ln): ln then puts a stray link inside it, removed here, and the dir wins.
      ln -sn "$_orch_hit" "$_orch_root/$_orch_name" 2>/dev/null || _orch_made=no
      _orch_l=""
      [[ ! -L "$_orch_root/$_orch_name" ]] || _orch_l=$(readlink "$_orch_root/$_orch_name" 2>/dev/null) || _orch_l=""
      if [[ "$_orch_l" != "$_orch_hit" && -L "$_orch_root/$_orch_name/$_orch_hit" ]] &&
        [[ "$(readlink "$_orch_root/$_orch_name/$_orch_hit" 2>/dev/null)" == "$_orch_hit" ]]; then
        rm -f "$_orch_root/$_orch_name/$_orch_hit"
      fi
      if [[ "$_orch_made" == yes && "$_orch_l" == "$_orch_hit" ]]; then
        echo "orch_state_dir: $_orch_slug is repository $_orch_id, whose campaign state is in $_orch_root/$_orch_hit: using it ($_orch_name links there)" >&2
        printf -v "$1" '%s' "$_orch_root/$_orch_hit"
        return 0
      fi
    fi
  fi
  if [[ -d "$_orch_root/$_orch_name" ]]; then orch_state_dir_into "$1" "$_orch_slug"; return 0; fi   # made meanwhile
  printf -v "$1" '%s' "$_orch_root/$_orch_name"
  mkdir -p "$_orch_root/$_orch_name" || return 0
  [[ -z "$_orch_id" ]] || _orch_repo_id_pin "$_orch_root" "$_orch_root/$_orch_name" "$_orch_id"
}
# _orch_repo_id_lookup OWNER/REPO -> the repository id (one bounded gh-read.sh call); 1 when unknown
# or when ORCHESTRATE_REPO_ID_LOOKUP is off.
_orch_repo_id_lookup() {
  local _orch_i
  [[ "${ORCHESTRATE_REPO_ID_LOOKUP:-on}" != off ]] || return 1
  _orch_i=$(orch_run gh-read.sh --tries 2 --budget 15 --timeout 10 -- api "repos/$1" --jq .id 2>/dev/null) || return 1
  [[ "$_orch_i" =~ ^[0-9]+$ ]] || return 1
  echo "$_orch_i"
}
# _orch_repo_id_pin ROOT DIR ID: write DIR/repo-id (unless it is there) and report, once, another dir with ID.
_orch_repo_id_pin() {
  local _orch_d _orch_sid
  [[ "$3" =~ ^[0-9]+$ && ! -s "$2/repo-id" ]] || return 0
  if printf '%s\n' "$3" >"$2/repo-id.tmp.$$" 2>/dev/null; then
    mv "$2/repo-id.tmp.$$" "$2/repo-id" 2>/dev/null || rm -f "$2/repo-id.tmp.$$"
  fi
  for _orch_d in "$1"/*__*; do
    [[ -d "$_orch_d" && ! -L "$_orch_d" && "${_orch_d##*/}" != "${2##*/}" ]] || continue
    _orch_sid=""
    read -r _orch_sid 2>/dev/null <"$_orch_d/repo-id" || true
    if [[ "$_orch_sid" == "$3" ]]; then _orch_repo_id_dup_warn "$1" "$3"; return 0; fi
  done
}
# _orch_repo_id_dup_warn ROOT ID: say once (marker ROOT/.repo-id-dup-ID) which dirs share repository ID.
_orch_repo_id_dup_warn() {
  local _orch_d _orch_sid _orch_names=""
  [[ ! -e "$1/.repo-id-dup-$2" ]] || return 0
  for _orch_d in "$1"/*__*; do
    [[ -d "$_orch_d" && ! -L "$_orch_d" ]] || continue
    _orch_sid=""
    read -r _orch_sid 2>/dev/null <"$_orch_d/repo-id" || true
    [[ "$_orch_sid" != "$2" ]] || _orch_names+=" ${_orch_d##*/}"
  done
  echo "orch_state_dir: repository $2 has more than one campaign state dir in $1:$_orch_names; merge them into one and link the other name to it" >&2
  : >"$1/.repo-id-dup-$2" 2>/dev/null || true
}

# orch_git_net GIT-ARGS...: `git GIT-ARGS` for a network operation (fetch, push, pull, ls-remote)
# that must never wait for a person (#442).
# - GIT_TERMINAL_PROMPT=0 always. When neither GIT_SSH_COMMAND nor GIT_SSH is set, GIT_SSH_COMMAND
#   becomes core.sshCommand (else `ssh`) plus ` -o BatchMode=yes`; a set one is used exactly as given.
# - A time limit: ORCHESTRATE_GIT_NET_TIMEOUT seconds (default 90; 0 = none), through orch_timeout,
#   which stops git with everything it started. BatchMode does not stop an ssh agent that waits for
#   an approval (a 1Password IdentityAgent prompt); the limit does. On timeout it prints
#   `orch_git_net: timed-out after Ns: ...` on stderr and returns 124. A push that will run a
#   pre-push hook gets ORCHESTRATE_GIT_NET_HOOK_TIMEOUT instead (default 1800; 0 = none) unless
#   ORCHESTRATE_GIT_NET_TIMEOUT is set: a gate can take longer than any network wait.
# - The optional per-repo <state root>/OWNER__REPO/git-net.env (the repo is ORCHESTRATE_REPO, else
#   read from origin's URL of `-C DIR` or the cwd, with no gh call) is data, never sourced:
#   `KEY=value` lines (an optional `export `, blank lines and # comments skipped, one pair of
#   surrounding quotes dropped, no expansion) of GIT_CONFIG_KEY_<n>/GIT_CONFIG_VALUE_<n> pairs whose
#   key is url.<base>.insteadOf or url.<base>.pushInsteadOf (an HTTPS remote override); any other
#   line or key gets one warning on stderr and is ignored, so the file cannot run a command. Its
#   values reach git, never the caller.
# stdout passes through unbuffered; stderr streams live and, when git failed on an auth or prompt
# refusal, one more line follows it: `orch_git_net: prompt-refused: <first such stderr line>`.
# Exit: git's own status, or 124 on the time limit. No temp file outlives the call: stderr is kept
# in an unlinked one.
orch_git_net() {
  local dir="" slug="" envf="" url
  if [[ "${1:-}" == -C && $# -ge 2 ]]; then dir=$2; fi
  slug=${ORCHESTRATE_REPO:-}
  if [[ -z "$slug" ]]; then
    url=$(git ${dir:+-C "$dir"} config --get remote.origin.url 2>/dev/null) || url=""
    _orch_url_slug_into slug "$url"
  fi
  if [[ "$slug" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then
    orch_state_root_into envf
    envf="$envf/${slug//\//__}/git-net.env"
  fi
  # A subshell: the env file's values and the fds stay here; no caller `set -eu` can cancel git.
  (
    set +eu
    secs=${ORCHESTRATE_GIT_NET_TIMEOUT:-90}
    [[ "$secs" =~ ^[0-9]+$ ]] || secs=90
    if [[ -n "$envf" && -f "$envf" ]]; then _orch_git_net_env <"$envf"; fi
    export GIT_TERMINAL_PROMPT=0
    if [[ -z "${GIT_SSH_COMMAND:-}${GIT_SSH:-}" ]]; then
      sshc=$(git ${dir:+-C "$dir"} config --get core.sshCommand 2>/dev/null) || sshc=ssh
      export GIT_SSH_COMMAND="$sshc -o BatchMode=yes"
    fi
    sub=$1
    [[ -z "$dir" ]] || sub=${3:-}
    if [[ "$sub" == push && " $* " != *" --no-verify "* && -z "${ORCHESTRATE_GIT_NET_TIMEOUT:-}" ]]; then
      hook=$(git ${dir:+-C "$dir"} rev-parse --git-path hooks/pre-push 2>/dev/null)
      [[ -z "$hook" || "$hook" == /* ]] || hook="${dir:-.}/$hook"
      [[ ! -x "$hook" ]] || secs=${ORCHESTRATE_GIT_NET_HOOK_TIMEOUT:-1800}
    fi
    err=$(mktemp "${TMPDIR:-/tmp}/orch-git-net.XXXXXX") || { echo "orch_git_net: mktemp failed" >&2; exit 1; }
    # fd 3 writes and fd 4 reads the stderr copy; the name goes at once, so a kill leaves nothing.
    # shellcheck disable=SC2094  # one write and one read descriptor on purpose
    exec 3>"$err" 4<"$err" 5>&1
    rm -f "$err"
    # git's stderr goes through tee (live, to stderr and the copy); its stdout straight to fd 5.
    {
      if ((secs > 0)); then orch_timeout "$secs" git "$@"; else git "$@"; fi
    } 2>&1 1>&5 5>&- 3>&- 4>&- | tee /dev/fd/3 >&2
    rc=${PIPESTATUS[0]}
    if ((rc == 124 && secs > 0)); then
      echo "orch_git_net: timed-out after ${secs}s: an ssh agent or credential helper may be waiting for an approval (see failure-triage.md)" >&2
    elif ((rc != 0)); then
      line=$(grep -m1 -iE 'terminal prompts disabled|could not read (Username|Password)|Host key verification failed|Permission denied \(|BatchMode|Authentication failed|no tty present' <&4)
      [[ -z "$line" ]] || echo "orch_git_net: prompt-refused: $line" >&2
    fi
    exit "$rc"
  )
}
# _orch_git_net_env < FILE: export the url.<base>.insteadOf and url.<base>.pushInsteadOf pairs of a
# git-net.env (see orch_git_net) as GIT_CONFIG_KEY_<n>/GIT_CONFIG_VALUE_<n>, after any the caller
# set; warn once per other line or key. Never evaluates a value, and admits no key that runs a
# command (core.sshCommand, GIT_SSH_COMMAND, a credential helper): the file may come from a state
# store that other machines write to.
_orch_git_net_env() {
  local l k v n=0 i c=${GIT_CONFIG_COUNT:-0} keys=() vals=()
  [[ "$c" =~ ^[0-9]+$ ]] || c=0
  while IFS= read -r l || [[ -n "$l" ]]; do
    n=$((n + 1))
    l=${l%$'\r'}
    l=${l#"${l%%[![:space:]]*}"}
    [[ -n "$l" && "$l" != \#* ]] || continue
    l=${l#export }
    k=${l%%=*} v=${l#*=}
    if [[ "$l" != *=* || ! "$k" =~ ^GIT_CONFIG_(COUNT|(KEY|VALUE)_[0-9]+)$ ]]; then
      echo "orch_git_net: git-net.env line $n ignored: only GIT_CONFIG_COUNT, GIT_CONFIG_KEY_<n> and GIT_CONFIG_VALUE_<n> are read" >&2
      continue
    fi
    if [[ ${#v} -ge 2 && ( "$v" == \"*\" || "$v" == \'*\' ) ]]; then v=${v:1:${#v}-2}; fi
    case "$k" in
      GIT_CONFIG_KEY_*) keys[10#${k##*_}]=$v ;;
      GIT_CONFIG_VALUE_*) vals[10#${k##*_}]=$v ;;
      *) : ;; # the count is recomputed from the pairs kept
    esac
  done
  for i in "${!keys[@]}"; do
    if [[ "${keys[i]}" =~ ^[Uu][Rr][Ll]\..+\.([Pp][Uu][Ss][Hh])?[Ii][Nn][Ss][Tt][Ee][Aa][Dd][Oo][Ff]$ && -n "${vals[i]+set}" ]]; then
      export "GIT_CONFIG_KEY_$c=${keys[i]}" "GIT_CONFIG_VALUE_$c=${vals[i]}"
      c=$((c + 1))
    else
      echo "orch_git_net: git-net.env key ${keys[i]} ignored: only url.<base>.insteadOf and url.<base>.pushInsteadOf, each with its value, are read" >&2
    fi
  done
  ((c == 0)) || export GIT_CONFIG_COUNT=$c
}
# _orch_url_slug_into VAR URL: VAR=OWNER/REPO of a github.com or $GH_HOST (GitHub Enterprise) remote
# URL (https with or without credentials, ssh:// with or without a port, scp-like user@ such as
# git@ or a certificate's org-N@), a trailing / or .git dropped; else "".
_orch_url_slug_into() {
  local _orch_u=${2%/} _orch_s="" _orch_h='github\.com' _orch_re
  [[ -z "${GH_HOST:-}" || "$GH_HOST" =~ [^A-Za-z0-9.-] ]] || _orch_h+="|${GH_HOST//./\\.}"
  _orch_re='^(https://([^@/]*@)?|ssh://([^@/]*@)?|[A-Za-z0-9._-]+@)?('"$_orch_h"')(:[0-9]+)?[:/]([^/]+)/([^/]+)$'
  if [[ "$_orch_u" =~ $_orch_re ]]; then _orch_s="${BASH_REMATCH[6]}/${BASH_REMATCH[7]}"; _orch_s=${_orch_s%.git}; fi
  printf -v "$1" '%s' "$_orch_s"
}

# orch_conf_get FILE KEY: the value of the last `KEY=value` line in a per-repo config file (the
# state dir's approval-refresh.env, #441), one `KEY=value` per line, # comments, one pair of
# surrounding quotes dropped, whitespace after `=` trimmed, a ` # comment` outside quotes cut, and a quoted value with text after its closing quote taken whole. The file is data, never sourced. Prints nothing when FILE or KEY is
# missing.
orch_conf_get() {
  [[ -f "$1" ]] || return 0
  sed -e 's/\r$//' "$1" | awk -v k="$2" -v q="'" '
    { sub(/^[ \t]+/, "") }
    /^#/ { next }
    index($0, k "=") == 1 { v = substr($0, length(k) + 2); f = 1 }
    END {
      if (!f) exit
      sub(/^[ \t]+/, "", v)
      # A trailing ` # comment` ends the value only outside quotes.
      inq = ""
      for (i = 1; i <= length(v); i++) {
        ch = substr(v, i, 1)
        if (inq != "") { if (ch == inq) inq = "" }
        else if (ch == "\"" || ch == q) inq = ch
        else if (ch == "#" && i > 1 && substr(v, i - 1, 1) ~ /[ \t]/) { v = substr(v, 1, i - 1); break }
      }
      sub(/[ \t]+$/, "", v)
      # A value that is one quoted string loses its quotes; text after the closing quote keeps them
      # (a command like ./gradlew in quotes, then a task, is taken as written).
      c = substr(v, 1, 1)
      if ((c == "\"" || c == q) && index(substr(v, 2), c) == length(v) - 1) v = substr(v, 2, length(v) - 2)
      print v
    }'
}

# GraphQL or REST (#108, #109, #123). Claude Code cloud sessions answer every GraphQL call
# (`gh pr list`, `gh issue list`, `gh api graphql`) with an HTTP 403 that names GraphQL; scripts
# with a REST path (gh-issues.sh, gh-rest-pr.sh) then read over REST. ORCHESTRATE_GH_API=auto
# (default: GraphQL first, REST after a refusal) | rest (never try GraphQL) | graphql (never fall
# back). A refusal is remembered in <state root>/gh-no-graphql (its epoch) for 12 hours, so every
# later read on this state root, issue side and PR side, goes straight to REST until it expires.
#
# orch_gh_api NAME -> graphql | rest: what to try first. Exit 2, with a message naming NAME, when
# ORCHESTRATE_GH_API is not auto, rest or graphql (callers: `api=$(orch_gh_api x.sh) || exit 2`).
orch_gh_api() {
  local mode="${ORCHESTRATE_GH_API:-auto}" at memo
  case "$mode" in
    rest | graphql) echo "$mode"; return ;;
    auto) ;;
    *) echo "$1: ORCHESTRATE_GH_API must be auto, rest or graphql" >&2; return 2 ;;
  esac
  orch_state_root_into memo
  memo+=/gh-no-graphql
  if read -r at 2>/dev/null <"$memo" && [[ "$at" =~ ^[0-9]+$ ]] && (($(orch_now) - at < 43200)); then
    echo rest
  else
    echo graphql
  fi
}

# orch_gh_refused RC STDERR: true when a failed gh-read.sh call (its exit code and stderr text) is
# GitHub refusing GraphQL (exit 5, forbidden, and the message names "GraphQL"; the lower-case
# graphql in gh's "(https://api.github.com/graphql)" suffix does not count) and ORCHESTRATE_GH_API
# allows the fallback (auto). Then it records the refusal for orch_gh_api. Any other failure is
# the caller's to report.
orch_gh_refused() {
  local root
  root=$(orch_state_root)
  [[ "${ORCHESTRATE_GH_API:-auto}" == auto && "$1" == 5 && "$2" == *GraphQL* ]] || return 1
  if mkdir -p "$root" 2>/dev/null && orch_now >"$root/gh-no-graphql.tmp.$$" 2>/dev/null; then
    mv "$root/gh-no-graphql.tmp.$$" "$root/gh-no-graphql" 2>/dev/null || rm -f "$root/gh-no-graphql.tmp.$$"
  fi
  return 0
}

# orch_default_branch OWNER/REPO -> the repository's default branch. The `gh api repos/...` answer is
# cached in <state dir>/<owner>__<repo>/.default-branch (one line: written-at epoch, host, branch) and
# reused for ORCHESTRATE_DEFAULT_BRANCH_TTL seconds (default 3600; 0 or non-numeric = always ask)
# while the host (GH_HOST, default github.com) matches. The state dir is only read, never created,
# for a hit; an empty or null answer is never cached; a failed write is not an error (#518). The
# same answer's id pins an existing state dir that has no `repo-id` yet (orch_state_dir_into, #667).
orch_default_branch() {
  local root host="${GH_HOST:-github.com}" ttl="${ORCHESTRATE_DEFAULT_BRANCH_TTL:-3600}" now t h b branch id=""
  orch_state_root_into root
  local dir="$root/${1//\//__}"
  local cache="$dir/.default-branch"
  orch_now_into now
  if [[ "$ttl" =~ ^[0-9]+$ ]] && ((ttl > 0)) && read -r t h b 2>/dev/null <"$cache" &&
    [[ "$t" =~ ^[0-9]+$ && "$h" == "$host" && -n "$b" && "$b" != null ]] && ((now - t < ttl)); then
    echo "$b"
    return
  fi
  branch=$(gh api "repos/$1" | jq -r '.default_branch, (.id // "" | tostring)') || return
  if [[ "$branch" == *$'\n'* ]]; then id=${branch#*$'\n'} branch=${branch%%$'\n'*}; fi
  if [[ "$ttl" =~ ^[0-9]+$ && "$ttl" != 0 && -n "$branch" && "$branch" != null ]] &&
    mkdir -p "$dir" 2>/dev/null && printf '%s %s %s\n' "$now" "$host" "$branch" >"$cache.tmp.$$" 2>/dev/null; then
    mv "$cache.tmp.$$" "$cache" 2>/dev/null || rm -f "$cache.tmp.$$"
  fi
  [[ ! -d "$dir" || -L "$dir" || -z "$id" ]] || _orch_repo_id_pin "$root" "$dir" "$id"
  echo "$branch"
}

# orch_stacked_base_problem OWNER/REPO BASE: is BASE, the base of a PR stacked on another branch,
# already finished (#410)? Whatever merges into it then never reaches the default branch. Reads the
# PRs whose head is BASE, then the branch (protection and tip) once. An open PR from BASE wins
# outright; otherwise the newest closed one (by closed_at, merged or not) is BASE's own PR, and it
# counts only when the branch is NOT protected and its tip is still that PR's head: a protected
# base (develop) or one with commits since is live. Returns 0 and prints `base-merged:#M <target>`
# or `base-closed:#M <target>` (target: that PR's own base branch, where its work went and where a
# PR stacked on it should be retargeted), or `base-gone [<target>]` (the branch 404s; no target
# when no PR is known); 1 when nothing is proven (an open PR, a protected or moved base, a branch
# with no PR); 2 when a read failed or the branch answer is malformed.
orch_stacked_base_problem() {
  local repo=$1 base=$2 enc body pick sha br rc=0
  enc=$(jq -rn --arg f "$base" '$f | @uri | gsub("%2F"; "/")')
  body=$(orch_read_retry 3 gh api "repos/$repo/pulls?head=${repo%%/*}:$enc&state=all&per_page=20") || return 2
  pick=$(jq -r 'if any(.[]; .state == "open") then "open"
      else ([.[] | select(.state == "closed")] | sort_by(.closed_at) | last) as $c
        | if $c == null then "none"
          else "\(if $c.merged_at != null then "base-merged" else "base-closed" end):#\($c.number) \($c.head.sha) \($c.base.ref)" end
      end' <<<"$body" 2>/dev/null) || return 2
  [[ "$pick" != open ]] || return 1
  br=$(orch_read_retry 3 gh api "repos/$repo/branches/$enc") || rc=$?
  case "$rc" in
    0) ;;
    3) if [[ "$pick" == none ]]; then echo base-gone; else echo "base-gone ${pick##* }"; fi; return 0 ;;
    *) return 2 ;;
  esac
  jq -e 'type == "object" and has("protected") and (.commit.sha | type == "string")' <<<"$br" >/dev/null 2>&1 || return 2
  [[ "$pick" != none ]] || return 1
  [[ "$(jq -r .protected <<<"$br")" != true ]] || return 1
  sha=$(jq -r .commit.sha <<<"$br")
  read -r kind psha target <<<"$pick"
  [[ "$sha" == "$psha" ]] || return 1
  echo "$kind $target"
}

# orch_hold_of OWNER/REPO PR: is PR in the merge loop's hold file? Read through hold.sh list, never
# by parsing <state dir>/holds again. Prints `#N until:<event> since:<iso> <reason>` and returns 0
# when held, 1 when not, 2 when hold.sh could not read the file. Every merge path asks this before
# it merges (pr-merge.sh exit 14, merge-queue.sh outcome `held`; #202), so a hold set at any time,
# by hand or automatically, stops the merge. While a release freeze an older copy started is on
# (<state dir>/FREEZE; #208. `freeze.sh start` is retired, forward-fix.md, so only `freeze.sh end`
# touches it now) every PR is held: `#N until:freeze-end since:<iso> release freeze: <reason>`.
orch_hold_of() {
  local rows since why f
  rows=$(orch_run hold.sh list --repo "$1" 2>/dev/null) || return 2
  # No holds: awk would print nothing for a PR number, so it is not started (#112).
  [[ -z "$rows" && -n "${2#\#}" ]] || rows=$(awk -F'\t' -v pr="${2#\#}" '$1 == pr { printf "#%s until:%s since:%s %s\n", $1, $2, $3, $5 }' <<<"$rows")
  orch_state_root_into f
  f+="/${1//\//__}/FREEZE"
  if [[ -z "$rows" && -f "$f" ]]; then
    IFS=$'\t' read -r since why <"$f" || true
    rows="#${2#\#} until:freeze-end since:${since:-unknown} release freeze: ${why:--}"
  fi
  [[ -n "$rows" ]] || return 1
  printf '%s\n' "$rows"
}

# orch_review_hold_of OWNER/REPO PR [HEAD [BASE [GITDIR]]]: does PR's latest internal review verdict
# hold it? Read through review-ledger.sh latest. Prints `#N review:<verdict> since:<iso> head:<sha>
# <note>` and returns 0 when the latest verdict is not ship (fix-first, rethink, fixing, repairing,
# repaired), 1 when it is ship or there is none, 2 when the ledger could not be read. The merge
# paths ask it next to orch_hold_of (#206). With HEAD (the PR's full head SHA), a ship recorded
# --head R holds too unless orch_review_covers R HEAD (#210): `#N review:stale since:<iso> head:R
# ship at R does not cover HEAD: <why>`. A ship row with no head is not pinned. BASE defaults to
# the default branch, GITDIR to ORCHESTRATE_GIT_DIR or the current directory.
orch_review_hold_of() {
  local row rc=0 t p v h n s base why
  row=$(orch_run review-ledger.sh latest --repo "$1" --pr "${2#\#}" 2>/dev/null) || rc=$?
  ((rc != 3)) || return 1
  ((rc == 0)) || return 2
  IFS=$'\t' read -r t p v h n s <<<"$row"
  if [[ "$v" == ship ]]; then
    [[ -n "${3:-}" && -n "$h" && "$h" != - && "$3" != "$h"* ]] || return 1
    base=${4:-}
    [[ -n "$base" ]] || base=$(orch_default_branch "$1" 2>/dev/null) || base=""
    why=$(orch_review_covers "${5:-${ORCHESTRATE_GIT_DIR:-.}}" "$p" "$h" "$3" "$base") && return 1
    printf '#%s review:stale since:%s head:%s ship at %s does not cover %s: %s\n' "$p" "$t" "$h" "${h:0:9}" "${3:0:9}" "$why"
    return 0
  fi
  # A repairing or repaired row (#212) names its session.
  printf '#%s review:%s since:%s head:%s %s%s\n' "$p" "$v" "$t" "$h" "$n" "${s:+ session:$s}"
}

# orch_review_covers GITDIR PR REVIEWED HEAD BASE: does a review of REVIEWED still hold at HEAD
# (#210)? Yes (return 0) when they are the same commit, or when REVIEWED is an ancestor of HEAD and
# every commit in `git rev-list REVIEWED..HEAD --not origin/BASE` is a merge GitHub made from
# update-branch: committer GitHub <noreply@github.com>, two parents, one of them on origin/BASE,
# and a tree equal to the clean automatic merge of its parents (`git merge-tree --write-tree`,
# git 2.38+), so it carries nothing beyond the base. Anything else returns 1 and prints why: a
# merge made by hand (an agent's conflict resolution, or a web-editor resolution), a non-merge
# commit, a non-ancestor, or commits GITDIR does not have. Local git only, never the compare API
# (it also lists the base's own squash commits); it first fetches BASE and refs/pull/PR/head
# from origin into GITDIR, quietly, and reads what is there if that fails.
orch_review_covers() {
  local d=$1 pr=$2 r=$3 h=$4 base=$5 c ps cn ce after
  [[ "$r" != "$h" ]] || return 0
  [[ -n "$base" ]] || { echo "cannot verify: no base branch"; return 1; }
  orch_git_net -C "$d" fetch -q origin "+refs/heads/$base:refs/remotes/origin/$base" </dev/null >/dev/null 2>&1 || true
  git -C "$d" cat-file -e "$h^{commit}" 2>/dev/null ||
    orch_git_net -C "$d" fetch -q origin "refs/pull/$pr/head" </dev/null >/dev/null 2>&1 || true
  r=$(git -C "$d" rev-parse -q --verify "$r^{commit}" 2>/dev/null) || { echo "cannot verify: ${3:0:9} is not in $d"; return 1; }
  h=$(git -C "$d" rev-parse -q --verify "$h^{commit}" 2>/dev/null) || { echo "cannot verify: ${4:0:9} is not in $d"; return 1; }
  [[ "$r" != "$h" ]] || return 0
  git -C "$d" rev-parse -q --verify "refs/remotes/origin/$base^{commit}" >/dev/null 2>&1 ||
    { echo "cannot verify: origin/$base is not in $d"; return 1; }
  git -C "$d" merge-base --is-ancestor "$r" "$h" 2>/dev/null || { echo "${r:0:9} is not an ancestor of ${h:0:9}"; return 1; }
  after=$(git -C "$d" log --format='%H%x09%P%x09%cn%x09%ce' "$h" "^$r" "^refs/remotes/origin/$base") ||
    { echo "cannot verify: git log ${r:0:9}..${h:0:9} failed in $d"; return 1; }
  while IFS=$'\t' read -r c ps cn ce; do
    [[ -n "$c" ]] || continue
    orch_update_merge "$d" "$base" "$c" "$ps" "$cn" "$ce" || return 1
  done <<<"$after"
  return 0
}

# orch_update_merge GITDIR BASE COMMIT "PARENTS" COMMITTER-NAME COMMITTER-EMAIL: is COMMIT a merge
# GitHub made from update-branch (#210)? The test orch_review_covers and orch_last_write share: two
# parents, committer GitHub <noreply@github.com> (GitHub Enterprise <noreply@GH_HOST> on a GitHub
# Enterprise Server), one parent on origin/BASE (already fetched), and
# a tree equal to the clean automatic merge of its parents. Returns 0, or 1 and prints why. The
# caller passes the fields from its own `git log --format='%H%x09%P%x09%cn%x09%ce'`.
orch_update_merge() {
  local d=$1 base=$2 c=$3 ps=$4 cn=$5 ce=$6 p ok want tree
  # shellcheck disable=SC2086 # the parent list splits on spaces on purpose
  set -- $ps
  (($# == 2)) || { echo "${c:0:9} is not a merge"; return 1; }
  # GitHub Enterprise Server commits update-branch merges as "GitHub Enterprise
  # <noreply@GH_HOST>"; the tree check below still proves such a merge adds nothing.
  case "$cn <$ce>" in
    "GitHub <noreply@github.com>" | "GitHub Enterprise <noreply@${GH_HOST:-github.com}>") ;;
    *) echo "${c:0:9} is a merge made by hand ($cn <$ce>)"; return 1 ;;
  esac
  ok=no
  for p in "$1" "$2"; do
    ! git -C "$d" merge-base --is-ancestor "$p" "refs/remotes/origin/$base" 2>/dev/null || ok=yes
  done
  [[ "$ok" == yes ]] || { echo "${c:0:9} does not merge $base"; return 1; }
  want=$(git -C "$d" merge-tree --write-tree "$1" "$2" 2>/dev/null) || { echo "${c:0:9} is not a clean merge of its parents (or git is older than 2.38)"; return 1; }
  tree=$(git -C "$d" rev-parse "$c^{tree}")
  [[ "${want%%$'\n'*}" == "$tree" ]] || { echo "${c:0:9} changes more than the merge of $base"; return 1; }
}

# orch_last_write GITDIR HEAD BASE: the newest real write on a branch (#242), for "was this PR
# pushed recently" guards. GitHub's update-branch merge gives a PR a fresh head without anyone
# writing to it, so the head's time says nothing about a second writer. Prints
# `<sha><TAB><committer epoch><TAB><merges skipped>` for the commit with the newest committer time
# among those in `git log HEAD --not origin/BASE` that are not such a merge (orch_update_merge; a
# merge made by hand, a conflict resolution, is a write), or `-<TAB>-<TAB><n>` when there is none.
# origin/BASE must be fetched. Returns 1 when git cannot list HEAD's commits.
orch_last_write() {
  local d=$1 h=$2 base=$3 log c ps cn ce ct best=- bt=- skipped=0
  log=$(git -C "$d" log --format='%H%x09%P%x09%cn%x09%ce%x09%ct' "$h" "^refs/remotes/origin/$base" 2>/dev/null) || return 1
  while IFS=$'\t' read -r c ps cn ce ct; do
    [[ -n "$c" ]] || continue
    if orch_update_merge "$d" "$base" "$c" "$ps" "$cn" "$ce" >/dev/null; then skipped=$((skipped + 1)); continue; fi
    if [[ "$bt" == - ]] || ((ct > bt)); then best=$c bt=$ct; fi
  done <<<"$log"
  printf '%s\t%s\t%s\n' "$best" "$bt" "$skipped"
}

# orch_hold_hint HOLD -> what lifts a hold orch_hold_of printed: freeze.sh end, or hold.sh release.
orch_hold_hint() {
  if [[ "$1" == *until:freeze-end* ]]; then echo "freeze.sh end lifts it"; else echo "hold.sh release clears it"; fi
}

# orch_iso EPOCH -> 2026-01-02T03:04:05Z. A non-negative integer EPOCH with no leading zero is
# formatted by bash's printf (4.2+), in UTC, with no process: every log line and journal entry pays
# for it (#112). Anything else goes to jq, which formats or rejects it as before: bash 3.2, a
# fraction, garbage, a negative (printf reads -1 and -2 as "now" and "shell start") and a leading
# zero (printf reads 0123 as octal, and rejects 08).
orch_iso() {
  if [[ "$1" =~ ^(0|[1-9][0-9]{0,14})$ ]] && ((BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 2))); then
    TZ=UTC0 printf '%(%Y-%m-%dT%H:%M:%SZ)T\n' "$1"
  else
    jq -rn --argjson t "$1" '$t | strftime("%Y-%m-%dT%H:%M:%SZ")'
  fi
}
# orch_iso_into VAR EPOCH: VAR=$(orch_iso EPOCH) with no subshell on the printf path; orch_iso's
# status when jq has to format it.
orch_iso_into() {
  if [[ "$2" =~ ^(0|[1-9][0-9]{0,14})$ ]] && ((BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 2))); then
    TZ=UTC0 printf -v "$1" '%(%Y-%m-%dT%H:%M:%SZ)T' "$2"
  else
    local _orch_iso; _orch_iso=$(orch_iso "$2") || return; printf -v "$1" '%s' "$_orch_iso"
  fi
}

# orch_journal FILE JSON: write an operation journal entry atomically (temp file + mv).
orch_journal() {
  [[ "$1" != */* || -d "${1%/*}" ]] || mkdir -p "${1%/*}"
  printf '%s\n' "$2" >"$1.tmp.$$" && mv "$1.tmp.$$" "$1"
}

# orch_read_retry N CMD...: a bounded read. A `gh ...` read goes through gh-read.sh (typed errors,
# backoff, rate-limit handling, at most N attempts, refuses writes); anything else is run up to N
# times, ORCHESTRATE_READ_SLEEP seconds apart (default 2). Never wrap a mutation in it.
orch_read_retry() {
  local n=$1 i out
  shift
  if [[ "$1" == gh ]]; then
    shift
    orch_run gh-read.sh --tries "$n" --budget "${ORCHESTRATE_READ_BUDGET:-60}" -- "$@" 2>/dev/null
    return
  fi
  for ((i = 1; i <= n; i++)); do
    if out=$("$@" 2>/dev/null); then printf '%s\n' "$out"; return 0; fi
    ((i == n)) || sleep "${ORCHESTRATE_READ_SLEEP:-2}"
  done
  return 1
}

# orch_gql_read N [--json] gh CMD...: a bounded GraphQL read (gh-read.sh, at most N attempts) that
# tells the caller when GitHub refused GraphQL, which orch_read_retry hides (its stderr goes to
# /dev/null). Prints the body and returns 0; returns 1 on any other failure (nothing printed);
# returns 2 and prints `refused` when GraphQL was refused and ORCHESTRATE_GH_API is auto, after
# recording the refusal (orch_gh_refused) so every later read goes to REST. The caller switches to
# its REST path on 2 (and must not treat the printed `refused` as a body). --json asks gh-read.sh
# to check the body is JSON.
orch_gql_read() {
  local n=$1 rc=0 err out jsonflag=()
  shift
  if [[ "${1:-}" == --json ]]; then jsonflag=(--json); shift; fi
  [[ "${1:-}" != gh ]] || shift
  err=$(mktemp "${TMPDIR:-/tmp}/orch-gql-err.XXXXXX")
  out=$(orch_run gh-read.sh "${jsonflag[@]+"${jsonflag[@]}"}" --tries "$n" --budget "${ORCHESTRATE_READ_BUDGET:-60}" -- "$@" 2>"$err") || rc=$?
  if ((rc == 0)); then rm -f "$err"; printf '%s\n' "$out"; return 0; fi
  if orch_gh_refused "$rc" "$(cat "$err" 2>/dev/null || true)"; then rm -f "$err"; echo refused; return 2; fi
  rm -f "$err"
  return 1
}

# orch_rest_pr ARGS...: gh-rest-pr.sh ARGS (through orch_run). Prints its body and returns its
# status; its stderr is shown, prefixed with the calling script and subcommand, only when it fails,
# so the reason behind an exit 3 is not lost and a success stays quiet (#304, #310).
orch_rest_pr() {
  local err rc=0 out
  err=$(mktemp "${TMPDIR:-/tmp}/orch-rest-err.XXXXXX")
  out=$(orch_run gh-rest-pr.sh "$@" 2>"$err") || rc=$?
  if ((rc != 0)); then echo "${0##*/}: gh-rest-pr.sh $1 failed (exit $rc): $(cat "$err" 2>/dev/null || true)" >&2; fi
  rm -f "$err"
  printf '%s' "$out"
  return "$rc"
}

# orch_gh_priorityhigh|normal|low: declare this script's GitHub budget priority (gh-budget.sh):
# high for merges and main health, normal for ticks, repairs and lanes, low for nudges, backfills
# and sweeps. With ORCHESTRATE_GH_BUDGET=1, sourcing this file also puts the gh shim (gh-shim/gh)
# first on PATH, so every gh call, gh-read.sh's and third-party scripts' included, is paced.
orch_gh_priority() { export GH_BUDGET_PRIORITY="$1"; }

# --- spectra (#329): waaagh requires it for every host-level question -------------------------
# Spectra (github.com/kaeawc/spectra) observes the machine: load and its cause, process
# attribution, leftover processes, booted devices, toolchain faults. waaagh decides and coordinates.
# It is a hard dependency: a script that needs spectra calls orch_spectra_require with the
# capabilities it uses, and stops with one named error when spectra or a capability is missing.
# There is no fallback to waaagh's own host inspection.
# SPECTRA: the spectra binary (default `spectra` on PATH; tests point it at a stub).
# A capability is met when `spectra capabilities --json` lists it. Until spectra declares its
# diagnostic commands there (kaeawc/spectra#612), a subcommand that `spectra help` lists also meets it.
# The capabilities JSON's spectra_version must be a release at or above ORCH_SPECTRA_MIN_VERSION
# (a leading v is allowed), or a local source build; anything else is refused.
# Each JSON interface advertises its result schema and major version (result_schema); a field is
# only renamed or dropped with a new major (spectra docs/reference/capabilities.md). For the schemas
# waaagh reads (ORCH_SPECTRA_SCHEMAS, the shapes in spectra-contract.tsv), an interface of a required
# capability (CAP, or CAP.<variant> such as owner.under) at another major is refused, as is a
# capabilities manifest at another major.
ORCH_SPECTRA_MIN_VERSION=0.1.2
ORCH_SPECTRA_SCHEMAS="spectra.capabilities=1 spectra.load=1 spectra.orphans=1 spectra.owner.under=1 spectra.idle=1 spectra.devices=1"
ORCH_SPECTRA_INSTALL="install spectra $ORCH_SPECTRA_MIN_VERSION or newer: brew install kaeawc/tap/spectra, or build it from https://github.com/kaeawc/spectra (make build)"
_orch_spectra_caps="" _orch_spectra_help="" _orch_spectra_schemas=""
# orch_spectra_version_ok V: 0 when V is a source build or a release >= ORCH_SPECTRA_MIN_VERSION,
# 1 when it is an older release, 2 when it is not a version at all. Source builds: `go build`
# stamps dev..., `make build` stamps `git describe`, a bare commit hash when no tag is an ancestor.
# After X.Y.Z, git describe's -N-g<hash>, -dirty and +build metadata keep the release's rank; any
# other suffix is a prerelease (-rc1), which ranks below its release.
orch_spectra_version_ok() {
  local v=${1#v} i a b pre=0
  [[ "$v" == dev* || "$v" =~ ^[0-9a-f]{7,40}(-dirty)?$ ]] && return 0
  [[ "$v" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)(-[0-9]+-g[0-9a-f]+)?(-dirty)?(\+.*)?$ ]] ||
    { pre=1; [[ "$v" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)-[0-9A-Za-z.-]+(\+.*)?$ ]] || return 2; }
  local -a have=("${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}") want
  IFS=. read -r -a want <<<"$ORCH_SPECTRA_MIN_VERSION"
  for i in 0 1 2; do
    a=$((10#${have[i]})) b=$((10#${want[i]}))
    ((a > b)) && return 0
    ((a < b)) && return 1
  done
  return "$pre"
}
orch_spectra_bin() { echo "${SPECTRA:-spectra}"; }
# orch_spectra_require CAP...: 0 when spectra runs and meets every CAP; otherwise one line on
# stderr naming what is missing and how to install it, and 1. Each spectra read happens once per
# process.
orch_spectra_require() {
  local bin cap missing=""
  bin=$(orch_spectra_bin)
  if ! command -v "$bin" >/dev/null 2>&1; then
    echo "spectra: not found ($bin). waaagh requires it; $ORCH_SPECTRA_INSTALL" >&2
    return 1
  fi
  if [[ -z "$_orch_spectra_caps" ]]; then
    local json ver rc=0
    json=$("$bin" capabilities --json 2>/dev/null | jq -c 'select(.schema.name == "spectra.capabilities")' 2>/dev/null) || json=""
    _orch_spectra_caps=$(jq -r '.interfaces[]?.name' <<<"$json" 2>/dev/null) || _orch_spectra_caps=""
    if [[ -z "$_orch_spectra_caps" ]]; then
      echo "spectra: $bin capabilities --json gave no capability list; waaagh needs a spectra with the capabilities contract. $ORCH_SPECTRA_INSTALL" >&2
      return 1
    fi
    ver=$(jq -r '.spectra_version // "" | strings' <<<"$json" 2>/dev/null) || ver=""
    orch_spectra_version_ok "$ver" || rc=$?
    # "interface<TAB>schema<TAB>major" for each interface with a result schema; the manifest's own first.
    _orch_spectra_schemas=$(jq -r '["capabilities", .schema.name, .schema.version],
      (.interfaces[]? | select(.result_schema | type == "object") | [.name, .result_schema.name, .result_schema.version])
      | map(tostring) | @tsv' <<<"$json" 2>/dev/null) || _orch_spectra_schemas=""
    if ((rc != 0)); then
      _orch_spectra_caps=""
      if ((rc == 1)); then
        echo "spectra: $bin is ${ver#v}, below the required $ORCH_SPECTRA_MIN_VERSION. $ORCH_SPECTRA_INSTALL" >&2
      else
        echo "spectra: $bin capabilities --json gave no usable version (${ver:-none}). $ORCH_SPECTRA_INSTALL" >&2
      fi
      return 1
    fi
  fi
  local iface sname smajor want e used bad=""
  while IFS=$'\t' read -r iface sname smajor; do
    used=no
    [[ "$iface" != capabilities ]] || used=yes
    for cap in "$@"; do [[ "$iface" != "$cap" && "$iface" != "$cap".* ]] || used=yes; done
    want=""
    for e in $ORCH_SPECTRA_SCHEMAS; do [[ "${e%=*}" != "$sname" ]] || want=${e#*=}; done
    [[ "$used" == no || -z "$want" || "${smajor%%.*}" == "$want" ]] || bad="${bad:+$bad, }$sname v$smajor (waaagh reads v$want)"
  done <<<"$_orch_spectra_schemas"
  if [[ -n "$bad" ]]; then
    echo "spectra: $bin speaks a schema waaagh does not know: $bad. Update waaagh, or install a spectra it supports; $ORCH_SPECTRA_INSTALL" >&2
    return 1
  fi
  for cap in "$@"; do
    grep -qxF -- "$cap" <<<"$_orch_spectra_caps" && continue
    [[ -n "$_orch_spectra_help" ]] || _orch_spectra_help=$("$bin" help 2>&1 | awk '/^Subcommands:/ { on = 1; next } on && /^$/ { exit } on && /^  [a-z]/ { print $1 }' || true)
    grep -qxF -- "$cap" <<<"$_orch_spectra_help" || missing="${missing:+$missing }$cap"
  done
  if [[ -n "$missing" ]]; then
    echo "spectra: $bin lacks: $missing. Update it; $ORCH_SPECTRA_INSTALL" >&2
    return 1
  fi
}
# orch_worktree_home [DIR]: where new lane worktrees of DIR's repository (default the working
# directory's) belong (#394), whether or not it exists yet: ORCHESTRATE_WORKTREE_ROOT, else
# <WAAAGH_WORKTREE_HOME, default ~/worktrees.noindex>/<repo>, <repo> being the main checkout's
# directory name. Spotlight indexes no directory whose name ends in .noindex, nor anything below it.
# Returns 1 when ORCHESTRATE_WORKTREE_ROOT is unset and DIR is outside a git checkout, or neither
# WAAAGH_WORKTREE_HOME nor HOME is set (a hook or cron environment may lack HOME: no /worktrees.noindex).
orch_worktree_home() {
  local common name base=${WAAAGH_WORKTREE_HOME:-}
  if [[ -n "${ORCHESTRATE_WORKTREE_ROOT:-}" ]]; then echo "$ORCHESTRATE_WORKTREE_ROOT"; return; fi
  [[ -n "$base" ]] || { [[ -n "${HOME:-}" ]] && base=$HOME/worktrees.noindex; } || return 1
  common=$(git -C "${1:-.}" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
  name=${common%/}; name=${name%/.git}; name=${name%.git}; name=${name##*/}
  echo "$base/${name:-repo}"
}
# orch_worktree_root: where this checkout's lane worktrees live, resolved: orch_worktree_home when
# it exists, else the legacy <main checkout>/.claude/worktrees when that exists (an
# ORCHESTRATE_WORKTREE_ROOT that does not exist is not looked past); returns 1 when there is none.
orch_worktree_root() {
  local r common
  r=$(orch_worktree_home .) || r=""
  if [[ -z "${ORCHESTRATE_WORKTREE_ROOT:-}" && ! -d "$r" ]] && common=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null); then
    r=""
    [[ ! -d "$common/../.claude/worktrees" ]] || r="$common/../.claude/worktrees"
  fi
  [[ -n "$r" && -d "$r" ]] || return 1
  (cd "$r" && pwd -P)
}
# proc_cwds DIR...: one "PID<TAB>cwd" line per visible process whose working directory is a DIR or
# below one (spectra owner --under, #331), resolved; nothing when none is. Returns 1 when spectra
# is missing, too old for --under, or fails: callers then remove nothing. Spectra's exit 4 (none
# visible, but other users' processes could not be read) counts as none: only this user's
# processes work in this user's worktrees, as with the lsof listing this replaced.
proc_cwds() {
  local out rc=0 d dirs=()
  for d in "$@"; do [[ ! -d "$d" ]] || dirs+=("$d"); done   # a missing directory has nobody in it
  ((${#dirs[@]})) || return 0
  orch_spectra_require owner 2>/dev/null || return 1
  out=$(orch_spectra owner --under --json "${dirs[@]}" 2>/dev/null) || rc=$?
  case "$rc" in 0 | 3 | 4) ;; *) return 1 ;; esac
  jq -r '(.holders | arrays) | .[] | "\(.pid)\t\(.cwd)"' <<<"$out" 2>/dev/null || return 1
}
# orch_spectra ARGS...: run spectra with ARGS (after orch_spectra_require). Every spectra call in
# the scripts goes through here, so tests stub one place (spectra-lib.bats lints it).
orch_spectra() { "$(orch_spectra_bin)" "$@"; }
if [[ "${ORCHESTRATE_GH_BUDGET:-0}" == 1 ]]; then
  _orch_shim="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/gh-shim"
  case ":$PATH:" in *":$_orch_shim:"*) ;; *) export PATH="$_orch_shim:$PATH" ;; esac
fi

# --- Rerun verdicts and reruns.log (#275): one definition for main-health, triage-tick and
# failure-triage, so they cannot disagree about what a classifier verdict means. ---
# orch_verdict_rerunnable VERDICT: exit 0 when the verdict says "re-run, do not fix". Case-insensitive,
# `_` read as `-`.
orch_verdict_rerunnable() {
  local v
  v=$(printf '%s' "${1-}" | tr '[:upper:]_' '[:lower:]-')
  case "$v" in flake | known-flake | infra | rerun | rerun-dont-fix) return 0 ;; esac
  return 1
}
# orch_mirror_sig FILE -> kind (apt, pip, npm or maven) when FILE shows a package install that could
# not reach its public mirror (#217, #297): infrastructure, so a rerun is right and a code fix is not.
# The one definition, shared by failure-triage.sh and main-health.sh.
orch_mirror_sig() {
  local kind=""
  if grep -Eqi -e 'Failed to fetch https?://|Temporary failure resolving|Unable to connect to [^ ]*(ubuntu|debian|archive|security)|Could not resolve .(archive|security|deb)[^ ]*|Hash Sum mismatch|Could not get lock /var/lib/(apt|dpkg)|Some index files failed to download|Connection failed \[IP' "$1"; then kind=apt
  elif grep -Eqi -e 'Could not fetch URL https://pypi|(Read timed out|Connection (to|aborted)|Max retries exceeded).*(pypi|files\.pythonhosted)' "$1"; then kind=pip
  elif grep -Eqi -e 'npm (ERR!|error) (code )?(ETIMEDOUT|ECONNRESET|EAI_AGAIN|ENOTFOUND)|npm (ERR!|error) network' "$1"; then kind=npm
  elif grep -Eqi -e 'Could not transfer artifact|Could not (GET|HEAD) .https://(repo|plugins)\.(maven|gradle)' "$1"; then kind=maven
  fi
  [[ -n "$kind" ]] || return 1
  echo "$kind"
}
# orch_rerun_seen RUN_ID: exit 0 when the run's latest record in the log file named by the caller's
# $reruns (its state dir's reruns.log) is anything but a refused rerun. An `intent` with no outcome
# (the answer was lost) counts as re-run: reconciled by the snapshot, never replayed.
orch_rerun_seen() {
  [[ -f "${reruns:-}" ]] && awk -F'\t' -v r="run=$1" '$2 == r { last = $NF } END { exit !(last != "" && last !~ /^(full-)?failed/) }' "$reruns"
}

# --- host-wide CPU busy cores over a wait (#445) ----------------------------------------------------
# orch_busy_proc_stat CPUS S1 S2: busy cores between two "cpu ..." lines of /proc/stat:
# (delta total - delta idle - delta iowait) / delta total x CPUS. Prints nothing and fails when the
# lines are unreadable or no time passed.
orch_busy_proc_stat() {
  awk -v cpus="$1" 'NR == 1 { for (i = 2; i <= 9; i++) a[i] = $i + 0; next }
    { for (i = 2; i <= 9; i++) b[i] = $i + 0 }
    END { for (i = 2; i <= 9; i++) { t += b[i] - a[i] }
      idle = (b[5] - a[5]) + (b[6] - a[6])
      if (t <= 0) exit 1
      printf "%.2f\n", (t - idle) / t * cpus }' < <(printf '%s\n%s\n' "$2" "$3")
}
# orch_busy_top CPUS: busy cores from `top -l 2` output on stdin: the idle% of the last "CPU usage"
# line (the second sample; the first is the average since boot).
orch_busy_top() {
  awk -v cpus="$1" '/CPU usage:/ { for (i = 1; i < NF; i++) if ($(i + 1) ~ /^idle/) { v = $i; sub(/%/, "", v); idle = v; ok = 1 } }
    END { if (!ok) exit 1; printf "%.2f\n", (100 - idle) / 100 * cpus }'
}
# orch_busy_cores CPUS WAIT: busy cores measured over WAIT seconds (macOS: whole seconds, at least 1).
# $HOST_LOAD_BUSY_CMD (tests) replaces the measurement: it is run as CMD WAIT CPUS and prints cores.
orch_busy_cores() {
  local cpus=$1 wait=$2 s1 s2 w
  if [[ -n "${HOST_LOAD_BUSY_CMD:-}" ]]; then "$HOST_LOAD_BUSY_CMD" "$wait" "$cpus"; return; fi
  if [[ -r /proc/stat ]]; then
    s1=$(grep -m1 '^cpu ' /proc/stat) || return 1
    sleep "$wait"
    s2=$(grep -m1 '^cpu ' /proc/stat) || return 1
    orch_busy_proc_stat "$cpus" "$s1" "$s2"
  else
    w=$(awk -v w="$wait" 'BEGIN { w = int(w + 0.999); if (w < 1) w = 1; print w }')
    top -l 2 -n 0 -s "$w" 2>/dev/null | orch_busy_top "$cpus"
  fi
}
# orch_pause POINT: a named pause point, test-only (#482). A no-op unless ORCHESTRATE_PAUSE is
# POINT[,POINT...]:DIR and names POINT. Then it appends this process's pid to DIR/POINT.reached and
# blocks on the FIFO DIR/POINT.go until one line is written to it (pause_release in
# pause_helper.bash), so a test chooses the order in which racing processes pass their points.
# The wait is bounded: after ORCHESTRATE_PAUSE_TIMEOUT seconds (default 10) it appends its pid to
# DIR/POINT.timeout and goes on. Give each racing process its own DIR. The FIFO is opened read-write
# before the pid is written, so a release that comes before the read is never lost, and the wait is
# builtins only: no child process exists to inherit a lock fd while it pauses. Always returns 0.
orch_pause() {
  local spec=${ORCHESTRATE_PAUSE:-} go
  [[ "$spec" == *:* && ",${spec%%:*}," == *",$1,"* ]] || return 0
  go="${spec#*:}/$1.go"
  [[ -p "$go" ]] || mkfifo "$go" 8>&- 9>&- 2>/dev/null || [[ -p "$go" ]] || return 0
  {
    printf '%s\n' "${BASHPID:-$$}" >>"${spec#*:}/$1.reached"
    read -r -t "${ORCHESTRATE_PAUSE_TIMEOUT:-10}" _ || printf '%s\n' "${BASHPID:-$$}" >>"${spec#*:}/$1.timeout"
  } 2>/dev/null <>"$go" || true
  return 0
}
