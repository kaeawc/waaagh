#!/usr/bin/env bash
# WorktreeCreate / WorktreeRemove hook (#406): put the worktrees Claude Code makes for itself
# (`--worktree`, EnterWorktree, a subagent's `isolation: worktree`, background sessions) under the
# .noindex lane root Spotlight skips, `wt-root.sh path <name>`, instead of <repo>/.claude/worktrees.
# Wired by hooks/hooks.json. A WorktreeCreate hook replaces Claude Code's own git logic entirely, so
# this does what that logic does, at another path.
#
# Usage: worktree-create.sh create < payload.json   (payload: {"name","cwd"})
#        worktree-create.sh remove < payload.json   (payload: {"worktree_path"})
#   create: the repository is the one holding `cwd`. Runs `git worktree add -b worktree-<name>
#   <root>/<dir> <base>`, <dir> being <name> with each / as a + (as Claude Code stores it); <base>
#   is Claude Code's default, origin/HEAD (the remote's default branch, as last fetched: this hook
#   does not fetch), else HEAD with no origin/HEAD; or `cwd`'s HEAD when `worktree.baseRef` is
#   "head" in .claude/settings.local.json, .claude/settings.json (at the checkout's top) or
#   ~/.claude/settings.json, first found. Then copies the gitignored files `.worktreeinclude` names,
#   links as links (a failed copy is a note on stderr, never a failure); with ORCHESTRATE_CARGO_SEED=1,
#   seeds the new tree's cargo targets (cargo-seed.sh seed, #451; a note on failure). It never fails where Claude
#   Code's default would succeed, and never drops, prunes or removes a registration it did not make
#   in this run: a linked worktree of this repository (never the main checkout) that has
#   worktree-<name> checked out, is on disk, is not marked prunable and whose .git leads here,
#   wherever it is, is reused (its path printed), also when a concurrent create of the name won the
#   race (creates of one name take turns, a lock in the git dir); a kept worktree-<name> branch is checked out again; a path taken by anything (a lane on
#   its own branch in the shared root, a stray directory, any registration, even one whose directory
#   is gone) is left untouched and <path>-2, -3 ... is used. worktree-<name> held by a tree that is
#   not there fails with git's message, as the default does. A tree mid-rebase, -am or -bisect of
#   worktree-<name> (detached in git's listing) counts as holding it. At Claude Code's default
#   location (below) any valid worktree of this repository at the path is reused, whatever its
#   branch, as the default does. Known difference in the lane root: a hook tree whose branch was
#   switched or renamed is not resumed (a tree there on another branch may be a lane): a fresh
#   <path>-2 is made from the kept worktree-<name> or the base instead; nothing is lost. With
#   WAAAGH_WORKTREE_HOOK=off, or when wt-root.sh finds no root (a note on stderr), <root> is Claude
#   Code's default <base>/.claude/worktrees, <base> the main worktree, else (bare,
#   --separate-git-dir, submodule) the checkout's top. Refused: a name that is empty, has a control
#   character, a leading `-` or an empty, `.` or `..` part, or makes no valid branch; a directory
#   outside git (Claude Code's default fails there too). A colocated jj checkout gets a git
#   worktree, as by default. The payload is read with jq when it runs, else python3 when it can
#   import json, else in bash: top-level string fields only, and a value with a \uXXXX escape is
#   refused as unread.
#   remove: removes worktree_path with `git worktree remove` (never --force: a tree with changes
#   stays, and the hook fails so Claude Code reports it kept) and then its branch with
#   `git branch -d` (an unmerged branch stays). Only a linked worktree (its git dir is not the
#   common one; bare repositories included) of this repository below its lane root or the
#   <base>/.claude/worktrees create uses, that has worktree-<name> checked out, <name> matching its
#   directory (with any -N); any other path is left alone (a note on stderr, exit 0), and so is a
#   missing one.
# Output: create prints the worktree's absolute, symlink-free path as its only stdout line; git's
#   own output and every message go to stderr.
# Exit: 0 | 1 refused or failed (create: Claude Code then fails the worktree; remove: the tree is
#   kept) | 2 usage
set -euo pipefail
# This script's directory with no subshell or dirname process (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac

usage="usage: worktree-create.sh create|remove < payload.json"
cmd=""
while (($#)); do
  case "$1" in
    -h | --help) awk 'NR == 1 { next } /^#/ { print; next } { exit }' "$0"; exit 0 ;;
    create | remove) [[ -z "$cmd" ]] || { echo "worktree-create.sh: one command at a time" >&2; exit 2; }; cmd=$1; shift ;;
    -*) echo "worktree-create.sh: unknown argument: $1 ($usage)" >&2; exit 2 ;;
    *) echo "worktree-create.sh: unexpected argument: $1 ($usage)" >&2; exit 2 ;;
  esac
done
[[ -n "$cmd" ]] || { echo "worktree-create.sh: $usage" >&2; exit 2; }

die() { echo "worktree-create.sh $cmd: $*" >&2; exit 1; }

# The payload parser, picked once: jq when it runs, else python3 when it can import json, else
# flat_get in bash (the hook must not fail a host for lack of jq: a failed WorktreeCreate fails
# every worktree). A jq or python3 that errors on a call falls through to the next one.
have_jq=no have_py=no
if command -v jq >/dev/null 2>&1 && jq -n 1 >/dev/null 2>&1; then have_jq=yes; fi
if command -v python3 >/dev/null 2>&1 && python3 -I -c 'import json' >/dev/null 2>&1; then have_py=yes; fi
# flat_get JSON KEY: KEY's string value among JSON's top-level fields, in bash. Decodes \" \\ \/
# \n \t \r \b \f; returns 3 when the value holds a \uXXXX escape (that needs jq or python3), 2 when
# JSON does not start as an object. A string of the right key nested deeper is never taken.
flat_get() {
  local s=$1 key=$2 i=0 n c depth=0 buf="" instr=no esc=no hasu=no lastkey="" colon=no
  s=${s#"${s%%[![:space:]]*}"}
  [[ "$s" == \{* ]] || return 2
  n=${#s}
  while ((i < n)); do
    c=${s:i:1}; i=$((i + 1))
    if [[ "$instr" == yes ]]; then
      if [[ "$esc" == yes ]]; then
        esc=no
        case "$c" in n) buf+=$'\n' ;; t) buf+=$'\t' ;; r) buf+=$'\r' ;; b) buf+=$'\b' ;; f) buf+=$'\f' ;; u) hasu=yes ;; *) buf+=$c ;; esac
      elif [[ "$c" == \\ ]]; then esc=yes
      elif [[ "$c" == '"' ]]; then
        instr=no
        if ((depth == 1)); then
          if [[ "$colon" == no ]]; then lastkey=$buf
          elif [[ "$lastkey" == "$key" ]]; then
            [[ "$hasu" == no ]] || return 3
            printf '%s\n' "$buf"; return 0
          else colon=no; fi
        fi
      else buf+=$c; fi
      continue
    fi
    case "$c" in
      '"') instr=yes buf="" hasu=no ;;
      '{' | '[') depth=$((depth + 1)) colon=no ;;
      '}' | ']') depth=$((depth - 1)) colon=no ;;
      ':') if ((depth == 1)); then colon=yes; fi ;;
      ',') if ((depth == 1)); then colon=no; fi ;;
    esac
  done
  return 0
}
# json_get JSON KEY [KEY2]: the string at .KEY (or .KEY.KEY2) of JSON, or nothing; returns 2 when
# JSON is not an object, 3 when only flat_get was left and could not decode the value. flat_get
# reads top-level fields only; for .KEY.KEY2 it looks for "KEY2": "head" anywhere (the one nested
# read is worktree.baseRef).
json_get() {
  local json=$1 a=$2 r rc
  if [[ "$have_jq" == yes ]] &&
    r=$(jq -r --arg a "$a" --arg b "${3:-}" 'if type == "object" then
        "o" + (((if $b == "" then .[$a] else (.[$a] | objects | .[$b]) end) // "") | strings) else "n" end' <<<"$json" 2>/dev/null) &&
    [[ "$r" == [on]* ]]; then
    [[ "$r" == o* ]] || return 2
    r=${r#o}; [[ -z "$r" ]] || printf '%s\n' "$r"; return 0
  fi
  if [[ "$have_py" == yes ]]; then
    rc=0
    python3 -I -c '
import json, sys
try:
    d = json.loads(sys.stdin.read())
except ValueError:
    sys.exit(2)
if not isinstance(d, dict):
    sys.exit(2)
for k in [k for k in sys.argv[1:] if k]:
    d = d.get(k) if isinstance(d, dict) else None
if isinstance(d, str):
    sys.stdout.write(d + "\n")' "$a" "${3:-}" <<<"$json" || rc=$?
    case "$rc" in 0 | 2) return "$rc" ;; esac
  fi
  if [[ -n "${3:-}" ]]; then
    [[ "$json" =~ \"$3\"[[:space:]]*:[[:space:]]*\"head\" ]] && echo head
    return 0
  fi
  flat_get "$json" "$a"
}
payload=$(cat)
rc=0; json_get "$payload" name >/dev/null || rc=$?
[[ "$rc" != 2 ]] || die "stdin is not a JSON object (the hook payload)"
field() {
  local rc=0
  json_get "$payload" "$1" || rc=$?
  [[ "$rc" != 3 ]] || die "the payload's $1 has a \\u escape, which needs jq or python3 to read"
}
# phys DIR: DIR resolved through symlinks.
phys() { (cd "$1" 2>/dev/null && pwd -P); }
# canon PATH: PATH with its parent resolved, for a PATH that may no longer exist.
canon() { local d; if d=$(phys "${1%/*}"); then printf '%s\n' "$d/${1##*/}"; else printf '%s\n' "$1"; fi; }

# worktrees GITDIR: one "path<TAB>branch<TAB>state" line per worktree git lists after the first
# (the main worktree, or a bare repository's own entry, is never one of ours); branch "-" when
# detached; state "locked", "prunable" (its directory is gone) or "-".
worktrees() {
  git -C "$1" worktree list --porcelain 2>/dev/null | awk '
    function out() { if (p != "" && n > 1) print p "\t" (b == "" ? "-" : b) "\t" (l ? "locked" : (pr ? "prunable" : "-")) }
    /^worktree / { out(); p = substr($0, 10); b = ""; l = 0; pr = 0; n++ }
    /^branch / { b = substr($0, 8) }
    /^locked/ { l = 1 }
    /^prunable/ { pr = 1 }
    END { out() }'
}
# listed_branch GITDIR REAL: when git lists REAL (each listed path resolved: git may record one
# through a symlink) as a linked worktree, print the branch it has checked out ("-" when detached).
listed_branch() {
  local p b st
  while IFS=$'\t' read -r p b st; do
    if [[ "$(phys "$p" || true)" == "$2" ]]; then printf '%s\n' "$b"; return 0; fi
  done < <(worktrees "$1")
  return 1
}
# path_state GITDIR PATH: the state of the linked worktree git registered at PATH; returns 1 when
# none is.
path_state() {
  local p b st want
  want=$(canon "$2")
  while IFS=$'\t' read -r p b st; do
    if [[ "$p" == "$2" || "$(canon "$p")" == "$want" ]]; then printf '%s\n' "$st"; return 0; fi
  done < <(worktrees "$1")
  return 1
}
# main_tree DIR: the main worktree of DIR's repository, resolved: the first one git lists, when
# it is a working tree's top (not a bare repository, nor the git dir that --separate-git-dir and
# submodules list first).
main_tree() {
  local first top
  first=$(git -C "$1" worktree list --porcelain 2>/dev/null | awk '
    NR == 1 { p = substr($0, 10) } /^$/ { done = 1 } !done && /^bare$/ { bare = 1 } END { if (!bare) print p }')
  [[ -n "$first" ]] && first=$(phys "$first") || return 1
  top=$(git -C "$first" rev-parse --show-toplevel 2>/dev/null) && top=$(phys "$top") || return 1
  [[ "$top" == "$first" ]] || return 1
  printf '%s\n' "$first"
}
# default_base DIR: where Claude Code's default puts DIR's repository's worktrees, below
# <it>/.claude/worktrees: the main worktree (main_tree), else DIR's checkout top. Create and remove
# share it, so remove takes every tree create put there.
default_base() { main_tree "$1" || { local t; t=$(git -C "$1" rev-parse --show-toplevel 2>/dev/null) && phys "$t"; }; }

if [[ "$cmd" == remove ]]; then
  wt=$(field worktree_path)
  [[ -n "$wt" ]] || die "the payload has no worktree_path"
  [[ -d "$wt" ]] || exit 0   # already gone: nothing to remove
  real=$(phys "$wt") || die "cannot enter $wt"
  leave() { echo "worktree-create.sh remove: left $wt in place: $1" >&2; exit 0; }
  { common=$(git -C "$real" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) && common=$(phys "$common"); } ||
    leave "not in a git checkout"
  { gitdir=$(git -C "$real" rev-parse --path-format=absolute --git-dir 2>/dev/null) && gitdir=$(phys "$gitdir"); } ||
    leave "not in a git checkout"
  # A linked worktree has its own git dir; the main checkout's is the common one.
  [[ "$gitdir" != "$common" ]] || leave "it is the main checkout"
  # Ours: below the lane root, or below <main worktree>/.claude/worktrees (the default location,
  # used with WAAAGH_WORKTREE_HOOK=off or when no lane root resolves; none for a bare repository).
  ours=no
  if root=$("$here/wt-root.sh" --repo-dir "$real" path 2>/dev/null) && rroot=$(phys "$root") && [[ "$real" == "$rroot"/* ]]; then ours=yes; fi
  # The default base create used: X/.claude/worktrees/<dir> (maybe through a link, as wt-root.sh
  # migrate --dir makes), X a checkout of this repository whose default_base is X itself.
  x=${real%/*/*/*}
  if [[ "$(phys "$x/.claude/worktrees" || true)" == "${real%/*}" ]] &&
    xc=$(git -C "$x" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) &&
    [[ "$(phys "$xc" || true)" == "$common" && "$(default_base "$x" || true)" == "$x" ]]; then ours=yes; fi
  [[ "$ours" == yes ]] || leave "not below the lane root ${root:-(none)} nor its repository's .claude/worktrees"
  branch=$(listed_branch "$common" "$real") || leave "git does not list it as a linked worktree of its repository"
  # And on the branch create gave it: worktree-<name>, the directory being <name> with each / stored
  # as + (and maybe a -N create added to dodge a taken path). A lane on any other branch, sharing
  # the lane root, is never removed here.
  b=${branch#refs/heads/} dir=${real##*/}
  own=${b//\//+}
  if [[ "$branch" != refs/heads/worktree-* ]] || { [[ "$dir" != "${own#worktree-}" ]] && ! [[ "$dir" =~ ^.+-[0-9]+$ && "${dir%-*}" == "${own#worktree-}" ]]; }; then
    leave "it is on ${b:-a detached HEAD}, not the worktree-<name> branch this hook gives its trees"
  fi
  git -C "$common" worktree remove "$real" >&2 || die "git worktree remove refused $wt (changed or untracked files, or locked): kept"
  git -C "$common" branch -d "$b" >&2 || echo "worktree-create.sh remove: kept branch $b (not merged)" >&2
  exit 0
fi

# The rule (#406): never fail where Claude Code's own git logic would succeed.
name=$(field name)
cwd=$(field cwd)
[[ -n "$name" ]] || die "the payload has no name"
[[ "$name" != *[[:cntrl:]]* ]] || die "refusing worktree name '$name': it has a control character"
[[ "$name" != -* ]] || die "refusing worktree name '$name': it starts with '-'"
IFS=/ read -r -a parts <<<"$name"
for part in "${parts[@]}"; do
  case "$part" in "" | . | ..) die "refusing worktree name '$name': it has an empty, '.' or '..' part" ;; esac
done
[[ "$name" != */ ]] || die "refusing worktree name '$name': it has an empty, '.' or '..' part"
folder=${name//\//+}   # as Claude Code stores it: a / in the name is a + in the directory name
branch="worktree-$name"
git check-ref-format --branch "$branch" >/dev/null 2>&1 || die "refusing worktree name '$name': $branch is not a valid branch name"
[[ -n "$cwd" ]] || cwd=$PWD
[[ -d "$cwd" ]] || die "cwd $cwd is not a directory"
# A directory outside git (a jj repository with no .git among them) fails here, as Claude Code's
# default fails there too. A colocated jj checkout (.jj and .git) gets a git worktree, as by default.
top=$(git -C "$cwd" rev-parse --show-toplevel 2>/dev/null) ||
  die "$cwd is not in a git checkout: Claude Code's worktrees need git (other version control needs its own WorktreeCreate hook)"
base_dir=$(default_base "$cwd") || base_dir=$(phys "$top")
{ common=$(git -C "$cwd" rev-parse --path-format=absolute --git-common-dir) && common=$(phys "$common"); } ||
  die "cannot read the git dir of $cwd"

# valid_tree PATH: PATH resolved, when it is the top of a linked worktree (not the main checkout)
# whose .git leads to this repository.
valid_tree() {
  local real c g t
  real=$(phys "$1") || return 1
  t=$(git -C "$real" rev-parse --show-toplevel 2>/dev/null) && [[ "$(phys "$t" || true)" == "$real" ]] || return 1
  c=$(git -C "$real" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) && c=$(phys "$c") || return 1
  g=$(git -C "$real" rev-parse --path-format=absolute --git-dir 2>/dev/null) && g=$(phys "$g") || return 1
  [[ "$c" == "$common" && "$g" != "$common" ]] || return 1
  printf '%s\n' "$real"
}
# holds REAL BRANCH-FIELD: the tree has worktree-<name> checked out, or is detached in the middle
# of a rebase or am of it (git counts that branch as in use there; the listing shows no branch),
# or of a bisect started from it.
holds() {
  local g f
  [[ "$2" == "refs/heads/$branch" ]] && return 0
  [[ "$2" == - ]] || return 1
  g=$(git -C "$1" rev-parse --path-format=absolute --git-dir 2>/dev/null) || return 1
  for f in "$g/rebase-merge/head-name" "$g/rebase-apply/head-name"; do
    [[ -f "$f" && "$(cat "$f")" == "refs/heads/$branch" ]] && return 0
  done
  [[ -f "$g/BISECT_START" && "$(cat "$g/BISECT_START")" == "$branch" ]]
}
# reuse_own: when a linked worktree (never the main one) of this repository holds worktree-<name>,
# print it and exit, as Claude Code's default reopens one. Only a tree that is there: its directory
# exists, git does not mark it prunable, and its .git leads to this repository. Any other holder is
# left as it is (the add then fails, as the default's does).
reuse_own() {
  local p b st real
  while IFS=$'\t' read -r p b st; do
    { [[ "$st" != prunable ]] && real=$(valid_tree "$p") && holds "$real" "$b"; } || continue
    echo "worktree-create.sh create: reusing the existing worktree $real ($branch)" >&2
    printf '%s\n' "$real"
    exit 0
  done < <(worktrees "$top")
  return 0
}

# One create of a name at a time (#611). Without it a create that loses to a concurrent create of
# the same name sees the winner's new branch before the winner's tree is registered and checked
# out: its own `worktree add -b` fails, reuse_own finds no tree yet, and it fails. Holding the lock,
# a waiter starts after the winner is done and reuses its tree. Creates of different names never
# wait on each other. The lock is a symlink in the git common dir,
# waaagh-worktree-create.<name>.lock (<name> as its directory, each character outside
# [A-Za-z0-9._+-] a _), whose target is its owner's PID: `ln -s` makes it and records its owner in
# one step, so no lock of this hook is ever without one. It is removed on exit. One whose owner is
# gone, or that names no owner and is 5 s old, is taken over: renamed to a name of this create's own,
# then checked to be the one judged stale (a live create's lock renamed in between is put back).
# Nothing about the lock fails a create (this hook never fails where Claude Code's default would
# succeed): after about a minute of waiting on a live owner, or when no lock can be made at all, the
# create goes ahead without it, with a note on stderr.
# lock_path FOLDER: the lock of a create whose directory name is FOLDER.
lock_path() {
  local k=${1//[^A-Za-z0-9._+-]/_} h
  # A long name is cut and tagged with a checksum of the whole of it, so a name and its -N never share a key.
  if ((${#k} > 120)); then h=$(printf '%s' "$1" | cksum) && k=${k:0:100}.${h// /-}; fi
  printf '%s\n' "$common/waaagh-worktree-create.$k.lock"
}
lock=$(lock_path "$folder")
held_locks=()   # every lock this create holds; all are released on exit
lock_note() { echo "worktree-create.sh create: $*: going ahead without the lock" >&2; }
lock_owner() { readlink "$lock" 2>/dev/null || true; }
unlock() {
  local l
  for l in ${held_locks[@]+"${held_locks[@]}"}; do
    if [[ "$(readlink "$l" 2>/dev/null || true)" == "$$" ]]; then rm -f "$l" 2>/dev/null || true; fi
  done
}
# lock_age: seconds since the lock (the link itself, not its target) was made; nothing when unknown.
lock_age() {
  local m now
  m=$(stat -c %Y "$lock" 2>/dev/null || stat -f %m "$lock" 2>/dev/null) || return 0
  now=$(date +%s 2>/dev/null) || return 0
  if [[ "$m" =~ ^[0-9]+$ && "$now" =~ ^[0-9]+$ ]]; then echo $((now - m)); fi
}
# take_over SEEN: remove the lock when it is still the one read as SEEN (its target; empty for a
# lock that names no owner). It is renamed first, so no other create's lock is ever removed: one
# made between the read and the rename is seen after it, and put back as it was.
take_over() {
  local held=$lock.stale.$$.$RANDOM back
  [[ "$(lock_owner)" == "$1" ]] || return 0
  mv "$lock" "$held" 2>/dev/null || return 0
  back=$(readlink "$held" 2>/dev/null || true)
  if [[ "$back" == "$1" ]]; then rm -rf "$held" 2>/dev/null || true; return 0; fi
  ln -sn "$back" "$lock" 2>/dev/null || echo "worktree-create.sh create: could not put back the lock of create $back (another create took it)" >&2
  rm -f "$held" 2>/dev/null || true
}
take_lock() {
  local i owner="" age="" orphan=0 fails=0
  for ((i = 0; i < 600; i++)); do
    # Held only when the lock now names this create: onto a directory `ln` makes the link inside it
    # (and so is not tried on one, which would also make it look new).
    if ! [[ -d "$lock" && ! -L "$lock" ]] && ln -sn "$$" "$lock" 2>/dev/null; then
      if [[ "$(lock_owner)" == "$$" ]]; then held_locks+=("$lock"); trap unlock EXIT; return 0; fi
      rm -f "$lock/$$" 2>/dev/null || true
    fi
    owner=$(lock_owner)
    # Put back by another create's takeover after this one's check: it is this create's lock.
    if [[ "$owner" == "$$" ]]; then held_locks+=("$lock"); trap unlock EXIT; return 0; fi
    if [[ "$owner" =~ ^[0-9]+$ ]]; then
      fails=0 orphan=0
      if ! kill -0 "$owner" 2>/dev/null; then take_over "$owner"; continue; fi
    elif [[ -L "$lock" || -e "$lock" ]]; then
      # Names no owner (not made by this hook, or unreadable): stale once 5 s old, or once seen so
      # for 5 s when its age cannot be read.
      fails=0 orphan=$((orphan + 1)) age=$(lock_age)
      if [[ -n "$age" && "$age" -ge 5 ]] || [[ -z "$age" && "$orphan" -ge 50 ]]; then take_over "$owner"; continue; fi
    else
      # ln failed with nothing there: an unwritable git dir, or a lock released just now.
      fails=$((fails + 1))
      if ((fails >= 3)); then lock_note "cannot make the lock $lock"; return 0; fi
    fi
    sleep 0.1 2>/dev/null || true
  done
  lock_note "$lock held by ${owner:-an unknown process} for over a minute"
}
# In a `||` list errexit is off inside take_lock: no failure there ends the hook.
take_lock || lock_note "the lock failed"
reuse_own

dest=""
if [[ "${WAAAGH_WORKTREE_HOOK:-on}" == off ]]; then
  echo "worktree-create.sh create: WAAAGH_WORKTREE_HOOK=off: using Claude Code's default location" >&2
elif ! dest=$("$here/wt-root.sh" --repo-dir "$cwd" path "$folder" 2>/dev/null) || [[ -z "$dest" ]]; then
  echo "worktree-create.sh create: wt-root.sh found no lane root: using Claude Code's default location" >&2
  dest=""
fi
if [[ -z "$dest" ]]; then
  dest=$base_dir/.claude/worktrees/$folder
  # At Claude Code's own location, do as it does: reuse whatever valid worktree of this repository
  # is there, whatever its branch or HEAD. (In the shared lane root a tree on another branch may be
  # a lane, so there only a worktree-<name> holder is reused, above.)
  if [[ -d "$dest" ]] && ! [[ "$(path_state "$top" "$dest" || true)" == prunable ]] && real=$(valid_tree "$dest"); then
    echo "worktree-create.sh create: reusing the existing worktree $real at Claude Code's default location" >&2
    printf '%s\n' "$real"
    exit 0
  fi
fi
# free PATH: nothing on disk there and no registration at all (a registration whose directory is
# gone may be a tree on a volume away for a moment: this hook never drops one it did not make).
free() { [[ ! -e "$1" && ! -L "$1" ]] && ! path_state "$top" "$1" >/dev/null; }
# Taken by something else (a lane in the shared root, a stray directory, any registration):
# never touch it, use the first free <path>-N instead.
# pick_free FROM: set n and dest to the first free $dest0-N from N=FROM.
pick_free() {
  n=$1
  until free "$dest0-$n"; do
    n=$((n + 1))
    ((n <= 100)) || die "$dest0 and $dest0-2 .. $dest0-100 are all taken: pick another name"
  done
  dest=$dest0-$n
}
# lock_dest: take the lock of the -N destination's folder name, the one a create of that literal
# name holds (#614). Names only get longer down a chain (a, then a-2, then a-2-2), so two creates
# never wait on each other in a circle; a lock that cannot be had is a note, as for the own lock.
# The own lock stays held; the destination's is let go (drop_dest) before the next -N.
dest_lock=""
lock_dest() {
  local own=$lock
  lock=$(lock_path "$folder-$n"); dest_lock=$lock
  take_lock || lock_note "the lock failed"
  lock=$own
}
drop_dest() {
  if [[ -n "$dest_lock" && "$(readlink "$dest_lock" 2>/dev/null || true)" == "$$" ]]; then rm -f "$dest_lock" 2>/dev/null || true; fi
  dest_lock=""
}
dest0=$dest fallback=no n=2
if ! free "$dest0"; then
  fallback=yes
  # Under the destination's lock a create of that name is done or not begun: look again.
  for ((try = 0; try < 100; try++)); do
    pick_free "$n"
    lock_dest
    if free "$dest"; then break; fi
    drop_dest
    n=$((n + 1))
  done
  echo "worktree-create.sh create: $dest0 is taken by something else: using $dest" >&2
fi

# worktree.baseRef: the first settings file that sets it, most specific first.
base_ref=""
for f in "$top/.claude/settings.local.json" "$top/.claude/settings.json" "${HOME:+$HOME/.claude/settings.json}"; do
  [[ -n "$f" && -f "$f" ]] || continue
  base_ref=$(json_get "$(cat "$f")" worktree baseRef 2>/dev/null) || base_ref=""
  [[ -z "$base_ref" ]] || break
done
if [[ "$base_ref" != head ]] && base=$(git -C "$top" rev-parse --verify --quiet 'refs/remotes/origin/HEAD^{commit}'); then :; else
  base=$(git -C "$cwd" rev-parse --verify --quiet 'HEAD^{commit}') || die "$cwd has no commit to branch from"
fi

mkdir -p "${dest%/*}"
# add_tree: add the worktree at the destination; made=yes only when this call's own `git branch`
# made worktree-<name> (it fails on a branch that exists, so a branch someone else made is never ours).
add_tree() {
  ok=yes made=no
  if ! git -C "$top" show-ref --verify --quiet "refs/heads/$branch" && git -C "$top" branch "$branch" "$base" >&2; then made=yes; fi
  # A kept branch is checked out again at its old tip.
  git -C "$top" worktree add "$dest" "$branch" >&2 || ok=no
}
add_tree
# A -N fallback whose add failed because another create now has that destination (#614): take the
# next free -N, up to 3 times. The branch this create made is dropped first when nothing has it
# checked out and it is still at the commit it was made at; one anyone else made or moved stays.
retries=0
while [[ "$ok" == no && "$fallback" == yes && "$retries" -lt 3 ]] && ! free "$dest"; do
  if [[ "$made" == yes && "$(git -C "$top" rev-parse --verify --quiet "refs/heads/$branch" || true)" == "$(git -C "$top" rev-parse "$base")" ]] && ! grep -q "	refs/heads/$branch	" < <(worktrees "$top"); then
    git -C "$top" branch -D "$branch" >/dev/null 2>&1 || true
  fi
  retries=$((retries + 1))
  drop_dest
  n=$((n + 1))
  pick_free "$n"
  lock_dest
  add_tree
done
if [[ "$ok" == no ]]; then
  # A concurrent create of the same name may have won: reuse its tree.
  reuse_own
  die "git worktree add $dest failed (git's message above)"
fi
real=$(phys "$dest") || die "cannot enter the new worktree $dest"

# .worktreeinclude: copy the files it names that git ignores (tracked files are already there).
# Links are copied as links (cp -P), never as what they point at. The worktree exists by now, so
# a failure here is a note, never a failed creation.
copy_includes() {
  LC_ALL=C comm -12 \
    <(git -C "$top" ls-files --others --ignored --exclude-from="$top/.worktreeinclude" | LC_ALL=C sort) \
    <(git -C "$top" ls-files --others --ignored --exclude-standard | LC_ALL=C sort) |
    while IFS= read -r f; do
      [[ -n "$f" && ! -e "$real/$f" && ! -L "$real/$f" ]] || continue
      mkdir -p "$real/$(dirname "$f")" && cp -P -p "$top/$f" "$real/$f" ||
        echo "worktree-create.sh create: could not copy $f (.worktreeinclude)" >&2
    done
}
if [[ -f "$top/.worktreeinclude" ]]; then
  copy_includes >&2 || echo "worktree-create.sh create: .worktreeinclude files not all copied" >&2
fi
# A new tree's cargo targets from the main-branch baseline (#451), behind ORCHESTRATE_CARGO_SEED=1;
# a failed seed is a note, never a failed creation.
if [[ "${ORCHESTRATE_CARGO_SEED:-}" == 1 ]]; then
  "$here/cargo-seed.sh" seed --dir "$real" >&2 || echo "worktree-create.sh create: cargo seed failed (cargo builds cold)" >&2
fi
printf '%s\n' "$real"
