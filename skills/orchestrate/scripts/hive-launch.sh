#!/usr/bin/env bash
# Launch-time checks for a Hive (hive.codes) worker (skills/hive-cloud-agent/SKILL.md, #459): the
# repository Snapshot's recorded toolchain hash and its staleness, the one-issue-per-worker check on
# a brief, and the context pack (the few files to read first and the files to stay off) a brief
# carries instead of a whole project map.
#
# Usage: hive-launch.sh <command> [options]
#   snapshot-hash   [--checkout DIR]   the toolchain hash of a checkout: sha256 over every tracked
#             lockfile, toolchain pin and setup file (Cargo.lock, go.sum, package-lock.json,
#             rust-toolchain.toml, .tool-versions, .hive/environment.yml, ...), each as path and
#             content hash. Prints hash= and files= (how many went in)
#   snapshot-record --repo OWNER/REPO --id SNAPSHOT_ID [--checkout DIR]
#             remember that Snapshot as the repository's, built from the checkout's current hash,
#             in <state root>/hive/snapshots.tsv (repo, id, hash, recorded_at; one row per repo)
#   snapshot-check  --repo OWNER/REPO [--checkout DIR]
#             snapshot_id, recorded_hash, current_hash, recorded_at and stale (yes|no|never), one
#             key=value per line. stale=yes also warns on stderr to rebuild the Snapshot; never
#             means none is recorded. A warning, not a refusal: exit 0 either way
#   one-issue  [--brief FILE] [--allow-multi]
#             the issue a brief (FILE, default stdin) names: #N, OWNER/REPO#N or .../issues/N.
#             Prints issue=N (empty when it names none). Refuses (exit 3) a brief that names more
#             than one issue, unless --allow-multi, which prints issues=N,M instead
#   context-pack  [--read FILE] [--avoid FILE] [--issue-body FILE] [--checkout DIR] [--max N]
#             the brief's "Context pack" section in Markdown. --read lists the files to read first
#             and --avoid the files to stay off (one path per line, # comments and blanks skipped;
#             - is stdin); --issue-body adds every backticked path in an issue's text to the read
#             list. At most --max (default 8) are listed, the rest named as a count on stderr.
#             With --checkout, a path not in it is marked (new). Refuses (exit 3) an empty read list
# Env: ORCHESTRATE_STATE_DIR (default ~/.claude/orchestrate), ORCHESTRATE_NOW (tests only)
# Exit: 0 ok | 2 usage | 3 refused (more than one issue, or no files to read)
set -euo pipefail
# This script's directory with no subshell or dirname process: every script start pays for it (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"

usage() { orch_usage >&2; exit 2; }
die() { echo "hive-launch.sh: $*" >&2; exit 2; }
cmd=${1:-}
case "$cmd" in
  snapshot-hash | snapshot-record | snapshot-check | one-issue | context-pack) shift ;;
  -h | --help) orch_usage; exit 0 ;;
  *) usage ;;
esac
repo="" id="" checkout="" brief=- allow_multi=0 read_f="" avoid_f="" body_f="" max=8
while (($#)); do
  # A value flag given last with nothing after it is a usage error (exit 2), not a silent set -e exit.
  case "$1" in --repo | --id | --checkout | --brief | --read | --avoid | --issue-body | --max)
    (($# >= 2)) || die "$1 needs a value" ;;
  esac
  case "$1" in
    --repo) repo=${2:-}; shift 2 ;;
    --id) id=${2:-}; shift 2 ;;
    --checkout) checkout=${2:-}; shift 2 ;;
    --brief) brief=${2:-}; shift 2 ;;
    --allow-multi) allow_multi=1; shift ;;
    --read) read_f=${2:-}; shift 2 ;;
    --avoid) avoid_f=${2:-}; shift 2 ;;
    --issue-body) body_f=${2:-}; shift 2 ;;
    --max) max=${2:-}; shift 2 ;;
    -h | --help) orch_usage; exit 0 ;;
    *) echo "hive-launch.sh: unknown argument: $1" >&2; usage ;;
  esac
done

case "$cmd" in
  snapshot-record | snapshot-check)
    [[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "$cmd needs --repo OWNER/REPO" ;;
esac
[[ "$cmd" != snapshot-record || "$id" =~ ^[A-Za-z0-9_.:-]+$ ]] || die "snapshot-record needs --id SNAPSHOT_ID (letters, digits, . _ : -)"
[[ "$max" =~ ^[1-9][0-9]*$ ]] || die "--max needs a positive number"

# readable FILE: - (stdin) or a file that can be read (a process substitution counts), else exit 2.
readable() { [[ "$1" == - || ( -r "$1" && ! -d "$1" ) ]] || die "no such file: $1"; }
sha256() { if command -v sha256sum >/dev/null; then sha256sum; else shasum -a 256; fi | cut -d' ' -f1; }

# The files a Snapshot's install depends on, by basename (or path for the few that need one).
# Kept to pins and lockfiles: a source change never makes a Snapshot stale, a dependency change does.
toolchain_re='(^|/)(Cargo\.lock|rust-toolchain(\.toml)?|go\.mod|go\.sum|go\.work|package-lock\.json|npm-shrinkwrap\.json|yarn\.lock|pnpm-lock\.yaml|bun\.lockb?|\.nvmrc|\.node-version|Gemfile\.lock|\.ruby-version|Podfile\.lock|Package\.resolved|poetry\.lock|uv\.lock|Pipfile\.lock|requirements[^/]*\.txt|\.python-version|\.tool-versions|mise\.toml|\.mise\.toml|flake\.lock|gradle-wrapper\.properties|libs\.versions\.toml|composer\.lock|mix\.lock|pubspec\.lock|\.xcode-version)$|(^|/)\.hive/environment\.ya?ml$|(^|/)\.claude/cloud-setup[^/]*$'

# toolchain_hash DIR -> "HASH COUNT": sha256 of "path<TAB>content sha" lines, sorted by path.
toolchain_hash() {
  local dir=$1 f lines="" n=0
  [[ -d "$dir" ]] || die "no such checkout: $dir"
  git -C "$dir" rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "not a git checkout: $dir"
  while IFS= read -r f; do
    [[ -f "$dir/$f" ]] || continue
    lines+="$f"$'\t'"$(sha256 <"$dir/$f")"$'\n'
    n=$((n + 1))
  done < <(git -C "$dir" ls-files | grep -E "$toolchain_re" | LC_ALL=C sort || true)
  printf '%s %s\n' "$(printf '%s' "$lines" | sha256)" "$n"
}

root=$(orch_state_root)
ledger="$root/hive/snapshots.tsv"

# paths FILE -> one path per line: # comments, blanks and surrounding space and backticks dropped.
paths() {
  local src=$1
  if [[ "$src" == - ]]; then cat; else cat "$src"; fi |
    sed -e 's/[[:space:]]#.*$//' -e 's/^#.*$//' -e 's/^[[:space:]]*[-*][[:space:]]\{1,\}//' -e 's/`//g' \
      -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's#^\./##' | awk 'NF'
}

# body_paths FILE -> every backticked token in an issue's text that looks like a repository path:
# no spaces or placeholders, and a slash or a file extension.
body_paths() {
  grep -oE '`[^` ]+`' "$1" | tr -d '`' | grep -vE '[<>{}$*]|^-|://' |
    grep -E '/|\.[A-Za-z0-9]{1,8}$' | grep -vE '^[0-9.]+$' | sed 's#^\./##' || true
}

case "$cmd" in
  snapshot-hash)
    th=$(toolchain_hash "${checkout:-.}"); read -r h n <<<"$th"
    printf 'hash=%s\nfiles=%s\n' "$h" "$n" ;;

  snapshot-record)
    th=$(toolchain_hash "${checkout:-.}"); read -r h _ <<<"$th"
    mkdir -p "${ledger%/*}"
    tmp=$(mktemp "${ledger%/*}/snapshots.XXXXXX")
    [[ ! -f "$ledger" ]] || awk -F'\t' -v r="$repo" '$1 != r' "$ledger" >"$tmp"
    printf '%s\t%s\t%s\t%s\n' "$repo" "$id" "$h" "$(orch_iso "$(orch_now)")" >>"$tmp"
    mv "$tmp" "$ledger"
    echo "recorded $repo snapshot $id hash $h" ;;

  snapshot-check)
    th=$(toolchain_hash "${checkout:-.}"); read -r h _ <<<"$th"
    row=""
    [[ ! -f "$ledger" ]] || row=$(awk -F'\t' -v r="$repo" '$1 == r { print; exit }' "$ledger")
    sid="" rh="" at=""
    [[ -z "$row" ]] || IFS=$'\t' read -r _ sid rh at <<<"$row"
    if [[ -z "$row" ]]; then stale=never
    elif [[ "$rh" == "$h" ]]; then stale=no
    else
      stale=yes
      echo "hive-launch.sh: warning: $repo's Snapshot $sid was built from other lockfiles or toolchain pins than the checkout's; workers will catch up on every launch. Rebuild it (Repository Snapshots) and run snapshot-record again" >&2
    fi
    printf 'snapshot_id=%s\nrecorded_hash=%s\ncurrent_hash=%s\nrecorded_at=%s\nstale=%s\n' \
      "${sid:--}" "${rh:--}" "$h" "${at:--}" "$stale" ;;

  one-issue)
    readable "$brief"
    if [[ "$brief" == - ]]; then text=$(cat); else text=$(cat "$brief"); fi
    # #N not inside a word (so a URL fragment or a colour such as #fff is skipped), or /issues/N.
    nums=$( { grep -oE '(^|[^A-Za-z0-9_&#/-])([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)?#[0-9]+\b' <<<"$text" | grep -oE '#[0-9]+$' | tr -d '#'
      grep -oE '/(issues|pull)/[0-9]+' <<<"$text" | grep -oE '[0-9]+$'; } | awk '!seen[$0]++' || true)
    count=0
    [[ -z "$nums" ]] || count=$(wc -l <<<"$nums" | tr -d ' ')
    if ((count <= 1)); then echo "issue=$nums"; exit 0; fi
    list=$(paste -sd, - <<<"$nums")
    if ((allow_multi)); then echo "issues=$list"; exit 0; fi
    echo "hive-launch.sh: refused: the brief names $count issues ($list). One issue per worker: launch one worker each, or pass --allow-multi when the owner chose to chain them" >&2
    exit 3 ;;

  context-pack)
    for f in "$read_f" "$avoid_f" "$body_f"; do [[ -z "$f" ]] || readable "$f"; done
    # seen is newline-delimited, so a path with a space in it is de-duplicated like any other.
    nl=$'\n' reads=() avoids=() seen=$'\n'
    add_read() { [[ "$seen" == *"$nl$1$nl"* ]] || { reads+=("$1"); seen+="$1$nl"; }; }
    if [[ -n "$read_f" ]]; then while IFS= read -r p; do add_read "$p"; done < <(paths "$read_f"); fi
    if [[ -n "$body_f" ]]; then while IFS= read -r p; do add_read "$p"; done < <(body_paths "$body_f"); fi
    if [[ -n "$avoid_f" ]]; then
      while IFS= read -r p; do
        if [[ "$seen" == *"$nl$p$nl"* ]]; then
          echo "hive-launch.sh: $p is in both lists; kept in the read list" >&2
          continue
        fi
        avoids+=("$p"); seen+="$p$nl"
      done < <(paths "$avoid_f")
    fi
    if ((${#reads[@]} == 0)); then
      echo "hive-launch.sh: refused: no files to read first; give --read or an --issue-body that names files" >&2
      exit 3
    fi
    if ((${#reads[@]} > max)); then
      echo "hive-launch.sh: $((${#reads[@]} - max)) more files left out of the read list (--max $max): ${reads[*]:max}" >&2
      reads=("${reads[@]:0:max}")
    fi
    ((${#reads[@]} >= 3)) || echo "hive-launch.sh: only ${#reads[@]} files to read first; a pack names 3 to 8" >&2
    [[ -z "$checkout" || -d "$checkout" ]] || die "no such checkout: $checkout"
    mark() { if [[ -n "$checkout" && ! -e "$checkout/$1" ]]; then printf -- '- `%s` (new)\n' "$1"; else printf -- '- `%s`\n' "$1"; fi; }
    printf '## Context pack\n\nRead these first, and only these until a step needs more:\n\n'
    for p in "${reads[@]}"; do mark "$p"; done
    if ((${#avoids[@]})); then
      printf '\nStay off these: other lanes write them, or they do not bear on this issue:\n\n'
      for p in "${avoids[@]}"; do printf -- '- `%s`\n' "$p"; done
    fi
    printf '\nSearch for anything else you need (grep, the symbol, the test name); do not read a project map end to end.\n' ;;
esac
