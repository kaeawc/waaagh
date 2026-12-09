#!/usr/bin/env bash
# Merge-sensitive paths: shared, append-mostly files (version catalogs, size-budget tests, generated
# contracts) where two PRs that are each green on their own base can merge cleanly in git and still
# break the default branch together. A PR that touches one may merge only when its head already
# contains the current base branch, or when a cheap merge-result check passes on head + base.
#
# Usage: merge-sensitive.sh paths --pr N [--head SHA] [--repo OWNER/REPO]
#        merge-sensitive.sh check --pr N --head SHA [--repo OWNER/REPO]
#                                 [--worktree DIR --check-cmd CMD]
#        merge-sensitive.sh drift --worktree DIR --base B [--repo OWNER/REPO]
#        merge-sensitive.sh constants --worktree DIR --base B [--pr N] [--repo OWNER/REPO]
#   paths   print each configured pattern the PR touches, one per line (nothing: touches none);
#           --head (pr-merge.sh passes the head it judges) starts the commit walk below there
#   check   one line: `clear: ...` (touches none, head contains the base, the base's newer
#           commits touch no protected path, or the merge-result check passed) or `stale: ...`
#           (touches a pattern and the base's newer commits touch a protected path; merge the base
#           in and wait for a green run, or pass a merge-result check)
#   drift   print each protected pattern that origin/B's commits since its merge-base with DIR's
#           HEAD touch (`git diff --name-only <merge-base> origin/B`, read locally), one per line
#           (nothing: unrelated drift). merge-queue.sh re-validates its front only then (#204).
#   constants  the version-constant verdict below for DIR's HEAD before the base is merged in
#           (merge-queue.sh runs it right before its base merge, #449): the value is read locally
#           from `git diff <merge-base> HEAD` and the base's from origin/B, so a bump the base
#           already has is caught while the diff still shows it. One line, `clear:`, `stale:` or
#           `unverified:`, exit 0, 3 or 9. With --pr N its recorded entries count and a stale
#           verdict is recorded; without (no PR opened yet) neither, the line names `the branch of
#           DIR` instead of `PR N`, and every open PR on B counts as earlier. Earlier open PRs are
#           read from GitHub as for `check`; nothing else is. Only DIR's diff, its own commits
#           (#554, below) and the PR's entries decide whether a constant is reached: no file
#           configured reads nothing at all, and none touched reads nothing from GitHub.
# Protected paths = the merge-sensitive patterns plus the shared manifests, one per line from
# <state dir>/merge-manifests and ORCHESTRATE_MERGE_MANIFESTS (same syntax; either one, even
# empty, replaces the default). Default, at the root or in any directory: package.json and the
# lockfiles (package-lock.json, yarn.lock, pnpm-lock.yaml, Cargo.lock, go.sum, Gemfile.lock,
# poetry.lock, uv.lock, libs.versions.toml) and schema files (*.schema.json, schema.graphql,
# schema.prisma). A manifest never makes a PR merge-sensitive; it only counts as drift.
#   --worktree, --check-cmd   the merge-result check: in a temporary detached worktree of DIR (any
#           clone of the repo), fetch the base and the head, merge the head into the base, and run
#           CMD there (e.g. `./gradlew help`, the budget test). A conflict or a failing CMD is stale.
# Patterns, one per line (`#` comments and blank lines ignored), from <state dir>/merge-sensitive
# and from ORCHESTRATE_MERGE_SENSITIVE (newline- or comma-separated). A pattern ending in `/` is a
# directory prefix; otherwise it is a bash glob over the repo path, where `*` also matches `/`
# (`gradle/libs.versions.toml`, `web/budget*.test.ts`, `contracts/`). No patterns: every PR is
# clear and nothing is read from GitHub. Renames count under both names.
# Version constants (#449), one per line from <state dir>/version-constants: a repo path, then
# whitespace, then an extended regex (bash `=~`) that matches the constant's line; its first group
# is the value, else the whole match (`src/cache.ts CACHE_SCHEMA_VERSION = ([0-9]+)`). Blank lines
# and lines starting with `#` are skipped. Each file is also a merge-sensitive pattern. `check` is
# then `stale` for a PR whose added lines set a configured constant when an earlier (lower number)
# non-draft open PR on the same base sets it to the same or a higher value (wait for that one to
# merge, then take the next value), or when the base already has the PR's value, or a higher
# number (take the next value). Values compare as numbers when both are; otherwise only equal
# values collide. A regex grep -E rejects is `unverified:` naming its line. No file: no change.
# Every constant-stale line starts `stale: PR N sets version constant` (`constants` with no PR:
# `stale: the branch of DIR sets version constant`); merge-queue.sh parks the item `blocked` on
# it: merging the base in cannot change the verdict, a new value can.
# Recorded verdicts: each constant-stale verdict adds `<pr> <file> <value>` to
# <state dir>/version-constants.stale, and `<pr> <file> <value> <rival>` to the sidecar
# <state dir>/version-constants.rivals when an earlier open PR (not the base) was the cause (temp
# files + mv, every write under one flock on version-constants.stale.lock, waited for up to 30 s
# (MERGE_SENSITIVE_LOCK_WAIT, for tests), so two writers never lose an entry). Why a sidecar
# (#573): the stale file keeps the three fields every version of this script reads; an older copy
# sharing the state dir (a stale plugin cache, another session) read a 4th field into the value
# and cleared the PR. A sidecar line counts only beside its entry; a 4-field line an earlier
# version wrote is still read, and split into the two files on the next write. Orphans (#582): an
# older copy drops an entry and leaves its sidecar line, and may add the same three fields again
# later (with no rival: the base had the value); the sidecar line must not come back into force.
# So while the sidecar has a line, every write ends the stale file with a `#rivals-end` line, and a
# sidecar line counts only for an entry above the last `#` line: every older copy keeps unknown
# lines where they are and appends its entries, so an entry it wrote has no rival from the sidecar
# (fail safe: never swept). A stale file with no `#` line (only this script's #573 version wrote
# both) is read as before. The mixed period (#582, decided): the 4-field reading stays with no end
# date; it costs one awk branch, and only copies older than #573 write such lines. A state dir
# leaves the period at this version's first write after the last such copy stopped (refresh stale
# plugin caches at session start); drop the 4-field reading only when no such copy can run. Once the base is
# merged in, the PR's diff may no longer show the constant (git merges two equal bumps cleanly), so
# while a PR has an entry the file stays in its `paths`, and `check` reads the constant at the PR's
# head: still `stale` while that value is not above both the recorded value and the base's; above
# both, the entry is dropped and the usual checks run. A dropped bump (#575): when no line the
# PR's diff adds sets the constant and the head's value is not the recorded one (the PR reverted
# its bump, or took the base's value), the entry is dropped too and the usual checks judge the PR
# afresh; they still hold a bump of its own that a merge of the base hides (below). At the
# recorded value it stays: a bump the base also made, which a rebase removed from the PR's
# history, leaves exactly that. Two limits of that rule: a PR that drops its bump to the base's
# value while the base is still at the recorded value stays held (it needs a new bump above both,
# or its line deleted by hand); and once the base has moved past the recorded value, a rebase that
# resolved the PR's bump to the base's value (no merge commit, no diff line) reads as a dropped
# bump and clears. A constant's file that GitHub lists with no patch (it leaves `patch` out of a
# large diff) is `unverified`, in the PR's own diff or an earlier open PR's: what it adds is
# unknown, not nothing.
# Sweep (#555): `check` first drops the PR's entries whose rival PR is closed unmerged, so the
# PR is no longer held for a value nobody took: one batched GraphQL read of the rivals' states
# (paced like every read here, orch_gh_priority normal), then one edit of both files under the
# same flock. A failed read keeps every entry (fail safe: the PR stays held); a merged or open
# rival keeps its entry. An entry without a rival (the base had the value) is never swept; delete
# a line by hand to clear a PR otherwise.
# A bump hidden before any check (#554): a branch brought up to date outside the merge queue
# (GitHub's "Update branch", a lane's own merge of origin/B) loses a bump the base also made from
# its diff, with nothing recorded. So with constants configured, `paths`, `check` and `constants`
# also read the PR's commits (`gh api pulls/N/commits`; for `constants`, `git rev-list --parents
# HEAD ^origin/B` in DIR), walk the first-parent chain from the head down to the fork point (the
# base commit the branch was cut from, not the merge-base after a merge) and cut it at each merge of
# the base (a merge with a parent past the first that is not one of the PR's commits). A constant is
# the PR's own when the newest of those stretches of its own commits that changes its value leaves
# it at a value other than the fork point's (the PR's own net change: a bump that a later commit of
# its own reverted is not its own); its value is then the head's, judged as if the diff showed it.
# Nor is a bump dropped to the base's value (#575): a stretch that starts at a merge of the base and
# leaves the value that merge's base parent had, or one followed by a merge that resolved the value
# to its base parent's (git takes the base's side unasked only when the PR's side did not change it,
# so that is a choice). An octopus merge is read like a merge when every constant has its first
# parent's value in it, and is `unverified` when one changes in it (which parent brought the value
# cannot be told); a merge whose first parent is not one of the PR's commits on the chain is
# `unverified` rather than guessed. Why not the head against the fork point alone: a PR that never
# touches the constant but merged in a base that bumped it differs from its fork point just as much,
# and would be held for a bump it never made. Why not record each PR's value the first time a check
# sees it: the update this is about lands before any check, so nothing would be recorded. The head
# is compared with the fork point first; equal values read nothing more. Limits: a rebase onto the
# base rewrites the fork point (the bump's commit then conflicts or drops). GitHub lists a PR's
# first 250 commits only: with 250 listed, `check` and `paths --head` read them all from the compare
# of the base with the head (paginated), and `paths` with no --head is unverified.
# Cost of a check that reaches a constant (the PR touches its file or has an entry): the PR's
# patch (1 paginated read), per recorded entry 1 read of the file at the head, per constant hit 1
# read of the file on the base, 1 `gh pr list` of the base's open PRs with their file names, and
# 1 paginated patch read per earlier non-draft one whose files include a hit's file (or list
# 100+ files). With constants configured, `paths` and `check` also read the PR's commits (1
# paginated read; with 250+, 1 read of the base, which `check` reuses, and 1 paginated compare); per octopus merge on the
# chain, 2 reads per constant; only when the chain has a merge of the base, per constant 2 reads of
# its file (head, fork point) and, when those differ, 2 per merge, and up to 2 more for a dropped
# bump. `check` adds 1 GraphQL read when the PR's entries name a rival. Each read is retried up to
# 3 times (gh-read.sh).
# Exit: 0 clear (check) or listed (paths) | 2 usage | 3 stale | 9 unverified (a read failed, or the
#       merge-result check could not be set up): treat as not clear
set -euo pipefail
# This script's directory with no subshell or dirname process: every script start pays for it (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"
orch_gh_priority normal

usage() { orch_usage >&2; exit 2; }
cmd=${1:-}
case "$cmd" in
  paths | check | drift | constants) shift ;;
  -h | --help) orch_usage; exit 0 ;;
  *) usage ;;
esac
repo="" pr="" head="" worktree="" check_cmd="" base=""
while (($#)); do
  case "$1" in
    --repo) repo=$2; shift 2 ;;
    --pr) pr=$2; shift 2 ;;
    --base) base=$2; shift 2 ;;
    --head) head=$2; shift 2 ;;
    --worktree) worktree=$2; shift 2 ;;
    --check-cmd) check_cmd=$2; shift 2 ;;
    *) echo "merge-sensitive.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done
if [[ "$cmd" == drift ]]; then
  [[ -n "$worktree" && -n "$base" && -z "$pr$head$check_cmd" ]] || usage
elif [[ "$cmd" == constants ]]; then
  [[ -n "$worktree" && -n "$base" && -z "$head$check_cmd" && "$pr" =~ ^[0-9]*$ ]] || usage
else
  [[ "$pr" =~ ^[0-9]+$ && -z "$base" ]] || usage
  [[ "$cmd" == paths && -z "$head" || ${#head} -ge 7 ]] || usage
  [[ -z "$worktree" && -z "$check_cmd" || -n "$worktree" && -n "$check_cmd" ]] ||
    { echo "merge-sensitive.sh: --worktree and --check-cmd go together" >&2; exit 2; }
fi

# clean: stdin without comments, blanks, surrounding space or repeats.
clean() { sed -e 's/#.*//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' | awk 'NF && !seen[$0]++'; }

# The configured patterns.
patterns() {
  local cfg
  cfg="$(orch_state_dir "$repo")/merge-sensitive"
  {
    [[ ! -f "$cfg" ]] || cat "$cfg"
    printf '%s\n' "${ORCHESTRATE_MERGE_SENSITIVE:-}" | tr ',' '\n'
    constants | cut -f1
  } | clean
}

# The configured version constants, "FILE<TAB>LINE NUMBER<TAB>REGEX" per line.
constants() {
  local cfg f re n=0
  cfg="$(orch_state_dir "$repo")/version-constants"
  [[ -f "$cfg" ]] || return 0
  while read -r f re; do
    n=$((n + 1))
    [[ -n "$re" && "$f" != \#* ]] || continue
    printf '%s\t%s\t%s\n' "$f" "$n" "$re"
  done <"$cfg"
}
# entries -> "PR FILE VALUE [RIVAL]" per recorded entry: the stale file's three fields, and the
# rival from the sidecar line with the same three (#573), or from a 4th field an earlier version
# of this script wrote into the stale file itself. A sidecar line with no such entry is ignored.
# Only entries above the stale file's last `#` line (`#rivals-end`, #582) take a sidecar rival; with
# no such line, every entry does.
entries() {
  { [[ ! -f "$rfile" ]] || sed 's/^/R /' "$rfile"; [[ ! -f "$sfile" ]] || sed 's/^/S /' "$sfile"; } |
    awk '$1 == "R" { if (NF == 5) rv[$2 " " $3 " " $4] = $5; next }
      $2 ~ /^#/ { m = n; next }
      NF > 1 { s[++n] = $0 }
      END {
        for (i = 1; i <= n; i++) {
          $0 = s[i]
          if (NF < 4) { print substr($0, 3); continue }
          k = $2 " " $3 " " $4; r = NF > 4 ? $5 : (m == "" || i <= m ? rv[k] : ""); print k (r != "" ? " " r : "")
        }
      }'
}
# record PR FILE VALUE [RIVAL]: a constant-stale verdict, kept until the PR's head value is above
# it; RIVAL is the earlier open PR that caused it. forget PR FILE: drop it. sweep PR "RIVAL...":
# drop the PR's entries naming one of those rivals (#555). All rewrite both files (the stale file,
# three fields a line, then `#rivals-end` when the sidecar has a line, #582; and the rivals
# sidecar, #573) through temp files and mv under one flock on
# $sfile.lock (fd 9, waited for up to 30 s), so writers for any constant are serialized and none
# loses another's entry; a legacy 4-field line is split into the two on the way. Status 1: the
# lock was not taken or a file could not be written, and the stale file is not replaced.
stale_edit() { # PR FILE [VALUE [RIVAL [SWEPT RIVALS]]]
  local rc=0
  { exec 9>>"$sfile.lock"; } 2>/dev/null || return 1
  perl -MFcntl=:flock -e '$SIG{ALRM} = sub { exit 1 }; alarm($ENV{MERGE_SENSITIVE_LOCK_WAIT} || 30); open(my $f, ">&=", 9) or exit 1; flock($f, LOCK_EX) or exit 1' || rc=1
  if ((rc == 0)); then
    # The sidecar goes first: a reader between the two mvs sees an entry with no rival at worst,
    # which the sweep keeps (fail safe), never a rival for an entry it does not have.
    entries | awk -v p="$1" -v f="$2" -v v="${3:-}" -v r="${4:-}" -v c=" ${5:-} " -v so="$sfile.tmp.$$" -v ro="$rfile.tmp.$$" '
      BEGIN { printf "" >so; printf "" >ro }
      !($1 == p && (f != "" ? $2 == f : NF > 3 && index(c, " " $4 " ") > 0)) { print $1, $2, $3 >so; if (NF > 3) { print >ro; nr++ } }
      END { if (v != "") { print p, f, v >so; if (r != "") { print p, f, v, r >ro; nr++ } } if (nr) print "#rivals-end" >so }' 2>/dev/null &&
      mv "$rfile.tmp.$$" "$rfile" && mv "$sfile.tmp.$$" "$sfile" || { rc=1; rm -f "$sfile.tmp.$$" "$rfile.tmp.$$"; }
  fi
  exec 9>&-
  return "$rc"
}
record() { stale_edit "$1" "$2" "$3" "${4:-}" || echo "merge-sensitive.sh: warning: could not record PR $1 in $sfile" >&2; }
forget() { stale_edit "$1" "$2" || echo "merge-sensitive.sh: warning: could not drop PR $1 from $sfile" >&2; }

# sweep_closed: drop PR $pr's entries whose rival PR is closed unmerged (#555), from one batched
# GraphQL read of the rivals' states. A failed read drops nothing.
sweep_closed() {
  local rivals q n closed
  rivals=$(entries | awk -v p="$pr" '$1 == p && $4 ~ /^[0-9]+$/ { print $4 }' | sort -nu)
  [[ -n "$rivals" ]] || return 0
  q='query($owner: String!, $name: String!) { repository(owner: $owner, name: $name) {'
  for n in $rivals; do q+=" p$n: pullRequest(number: $n) { number state }"; done
  closed=$(orch_read_retry 3 gh api graphql -f query="$q }}" -f owner="${repo%%/*}" -f name="${repo#*/}" \
    --jq '.data.repository[] | select(.state == "CLOSED") | .number') || return 0
  [[ -n "$closed" ]] || return 0
  stale_edit "$pr" "" "" "" "$(paste -sd' ' - <<<"$closed")" || echo "merge-sensitive.sh: warning: could not sweep PR $pr's entries in $sfile" >&2
}

# hidden_bumps -> "FILE<TAB>REGEX<TAB>VALUE" per configured constant the PR's own commits set but
# a merge of the base may hide from its diff (#554, header); VALUE is the head's. With 250+
# commits it also prints "<TAB>BASE" (no regex field: the callers' loops skip it), the base branch
# it read, so `check` does not read it again (#582). Status 9 with one `unverified:` line instead
# when a read fails.
hidden_bumps() {
  local rows walk octs pairs f no re tip fork hv fv s e bp sv ev nv nbp o op1 ov pv bv own rc b
  if [[ "$cmd" == constants ]]; then
    rows=$(git -C "$worktree" rev-list --parents HEAD "^$bref" 2>/dev/null) || { echo "unverified: could not list the commits of HEAD in $worktree"; return 9; }
  else
    rows=$(orch_read_retry 3 gh api --paginate "repos/$repo/pulls/$pr/commits?per_page=100" --jq '.[] | "\(.sha) \([.parents[].sha] | join(" "))"') ||
      { echo "unverified: the commits of PR $pr could not be read"; return 9; }
    # GitHub lists the oldest 250 only: with no head to find, the walk would start mid-history.
    # With one (#575), the compare of the base with the head lists them all, page by page.
    if [[ $(wc -l <<<"$rows") -ge 250 ]]; then
      [[ -n "$head" ]] || { echo "unverified: PR $pr has 250+ commits (GitHub lists no more) and no --head was given, so a version bump hidden by a merge of the base cannot be ruled out"; return 9; }
      b=$(orch_read_retry 3 gh api "repos/$repo/pulls/$pr" --jq .base.ref) && [[ -n "$b" ]] ||
        { echo "unverified: the base branch of PR $pr could not be read"; return 9; }
      rows=$(orch_read_retry 3 gh api --paginate "repos/$repo/compare/$b...$head?per_page=100" --jq '.commits[] | "\(.sha) \([.parents[].sha] | join(" "))"') ||
        { echo "unverified: the commits of PR $pr (250+) could not be read from ${head:0:9}"; return 9; }
      printf '\t%s\n' "$b"
    fi
  fi
  [[ -n "$rows" ]] || return 0
  # "START END [BASE PARENT]" per stretch of the PR's own commits, newest first, the last one
  # starting at the fork point; nothing when the first-parent chain has no merge of the base. Before
  # them, "o SHA FIRST-PARENT" per octopus merge on the chain. The chain starts at $head, or for
  # `paths` (no head given) at the one commit that is no other's parent. A merge cuts it when a
  # parent past the first is not one of the PR's commits; an octopus is read like any merge once
  # the constants are found unchanged in it (#575, below). A merge whose first parent is not one of
  # the PR's commits while another is (the branch merged onto main) on that chain: status 2 and what
  # it is, never a guess. A first commit that merges another branch onto the fork point (no parent
  # the PR's) is read as a merge.
  rc=0
  walk=$(awk -v h="$head" '
    { in_pr[$1] = 1; row[$1] = $0; for (i = 2; i <= NF; i++) child[$i] = 1; if (h != "" && index($1, h) == 1) cur = $1 }
    END {
      if (h == "") for (c in in_pr) if (!(c in child)) { tips++; cur = c }
      if (cur == "" || tips > 1) exit 1
      end = cur
      while (cur in in_pr) {
        np = split(row[cur], a, " ") - 1; mine = 0; cut = 0
        for (i = 3; i <= np + 1; i++) if (a[i] in in_pr) mine = 1; else cut = 1
        if (np > 1 && !(a[2] in in_pr) && mine) { print "a merge " substr(cur, 1, 9) " whose first parent is not one of its commits"; exit 2 }
        if (np > 2) print "o " cur " " a[2]
        if (cut) { out = out cur " " end (np == 2 ? " " a[3] : "") "\n"; end = a[2]; n++ }
        cur = a[2]
      }
      if (n && cur != "") printf "%s%s %s\n", out, cur, end
    }' <<<"$rows") || rc=$?
  ((rc != 1)) || { echo "unverified: the head${head:+ ${head:0:9}} of $who is not among its commits (250+ commits, or the head moved)"; return 9; }
  ((rc == 0)) || { echo "unverified: $who has ${walk##*$'\n'} on its first-parent chain, so whether its own commits set a version constant cannot be judged"; return 9; }
  octs=$(grep '^o ' <<<"$walk" || true) pairs=$(grep -v '^o ' <<<"$walk" || true)
  # An octopus that changes a constant: which parent brought the value cannot be told.
  while read -r _ o op1; do
    [[ -n "$o" ]] || continue
    while IFS=$'\t' read -r f no re; do
      rc=0; ov=$(value_at "$f" "$re" "$o") || rc=$?
      ((rc != 9)) || { echo "unverified: $f could not be read at ${o:0:9}"; return 9; }
      rc=0; pv=$(value_at "$f" "$re" "$op1") || rc=$?
      ((rc != 9)) || { echo "unverified: $f could not be read at ${op1:0:9}"; return 9; }
      [[ "$ov" == "$pv" ]] || { echo "unverified: $who has an octopus merge ${o:0:9} that changes $f on its first-parent chain, so whether its own commits set a version constant cannot be judged"; return 9; }
    done <<<"$consts"
  done <<<"$octs"
  [[ -n "$pairs" ]] || return 0
  tip=${pairs%%$'\n'*} fork=${pairs##*$'\n'}
  tip=${tip#* } tip=${tip%% *} fork=${fork%% *}
  while IFS=$'\t' read -r f no re; do
    rc=0; hv=$(value_at "$f" "$re" "$tip") || rc=$?
    ((rc != 9)) || { echo "unverified: $f could not be read at ${tip:0:9}"; return 9; }
    rc=0; fv=$(value_at "$f" "$re" "$fork") || rc=$?
    ((rc != 9)) || { echo "unverified: $f could not be read at ${fork:0:9}"; return 9; }
    [[ -n "$hv" && "$hv" != "$fv" ]] || continue
    nv="" nbp=""
    while read -r s e bp; do
      rc=0; sv=$(cached_value "$f" "$re" "$s") || rc=$?
      ((rc != 9)) || { echo "unverified: $f could not be read at ${s:0:9}"; return 9; }
      rc=0; ev=$(cached_value "$f" "$re" "$e") || rc=$?
      ((rc != 9)) || { echo "unverified: $f could not be read at ${e:0:9}"; return 9; }
      # The newest stretch that changes it decides: its own only when it leaves another value than
      # the fork point's (a bump its own commits later reverted is not its own), and the bump was
      # not dropped to the base's value (#575): the stretch starts at a merge of the base and sets
      # the value that merge brought in, or the merge right after it resolved it to the base's.
      if [[ "$sv" != "$ev" ]]; then
        own=yes
        [[ "$ev" != "$fv" ]] || own=no
        if [[ "$own" == yes && -n "$bp" ]]; then
          rc=0; bv=$(value_at "$f" "$re" "$bp") || rc=$?
          ((rc != 9)) || { echo "unverified: $f could not be read at ${bp:0:9}"; return 9; }
          [[ "$bv" != "$ev" ]] || own=no
        fi
        if [[ "$own" == yes && -n "$nbp" && "$nv" != "$ev" ]]; then
          rc=0; bv=$(value_at "$f" "$re" "$nbp") || rc=$?
          ((rc != 9)) || { echo "unverified: $f could not be read at ${nbp:0:9}"; return 9; }
          [[ "$bv" != "$nv" ]] || own=no
        fi
        [[ "$own" == no ]] || printf '%s\t%s\t%s\n' "$f" "$re" "$hv"
        break
      fi
      nv=$sv nbp=$bp
    done <<<"$pairs"
  done <<<"$consts"
}
# cached_value FILE REGEX REF: value_at, but the head's and the fork point's values already read
# by hidden_bumps ($tip/$hv, $fork/$fv) are not read again.
cached_value() {
  case "$3" in
    "$tip") printf '%s\n' "$hv" ;;
    "$fork") printf '%s\n' "$fv" ;;
    *) value_at "$@" ;;
  esac
}

# le A B: A <= B as numbers when both are plain numbers, else A == B.
le() { if [[ "$1" =~ ^[0-9]{1,18}$ && "$2" =~ ^[0-9]{1,18}$ ]]; then ((10#$1 <= 10#$2)); else [[ "$1" == "$2" ]]; fi; }

# added N -> "FILE<TAB>LINE" for each line PR N's patch adds, and "<TAB>FILE" (an empty first
# field, which value_in never matches) for each file listed with no patch: GitHub leaves `patch` out
# of a large or binary diff, so what that file adds is unknown, not nothing (see no_patch).
added() {
  orch_read_retry 3 gh api --paginate "repos/$repo/pulls/$1/files?per_page=100" \
    --jq '.[] | .filename as $f | if .patch == null then "\t\($f)" else .patch | split("\n")[] | select(startswith("+") and (startswith("+++") | not)) | "\($f)\t\(.[1:])" end'
}

# no_patch FILE ROWS: status 0 when ROWS (added's) list FILE with no patch.
no_patch() { grep -Fxq -- $'\t'"$1" <<<"$2"; }

# value_in FILE REGEX ROWS -> "VALUE<TAB>LINE" for the first of ROWS ("FILE<TAB>LINE") in FILE
# whose line matches REGEX; status 1 when none does.
value_in() {
  local rf t
  while IFS=$'\t' read -r rf t; do
    if [[ "$rf" == "$1" && "$t" =~ $2 ]]; then printf '%s\t%s\n' "${BASH_REMATCH[1]-${BASH_REMATCH[0]}}" "$t"; return 0; fi
  done <<<"$3"
  return 1
}

# self_added -> added "$pr", or for `constants` the lines `git diff <merge-base> HEAD` adds in DIR
# (the same "FILE<TAB>LINE" rows, read locally).
self_added() {
  [[ "$cmd" == constants ]] || { added "$pr"; return; }
  git -C "$worktree" diff --no-ext-diff --no-color --no-renames --no-prefix -U0 "$mb" HEAD -- "${touched[@]}" |
    awk '/^\+\+\+ / { f = substr($0, 5); next } /^\+/ { print f "\t" substr($0, 2) }'
}

# read_mine: $mine (const_check's) from self_added, read once; status 9 with one `unverified:` line
# when it cannot be read.
read_mine() {
  [[ -z "$mine_read" ]] || return 0
  if mine=$(self_added); then mine_read=1; return 0; fi
  if [[ "$cmd" == constants ]]; then echo "unverified: could not diff HEAD against its merge-base with origin/$base in $worktree"; else echo "unverified: the patch of PR $pr could not be read"; fi
  return 9
}

# value_at FILE REGEX REF -> the constant's value in FILE at REF (one contents read; for
# `constants`, `git show REF:FILE` in DIR, where a file missing at REF is status 1). Status 1: no
# line of the file matches; status 9: the file could not be read.
value_at() {
  local body v
  if [[ "$cmd" == constants ]]; then
    git -C "$worktree" cat-file -e "$3:$1" 2>/dev/null || return 1
    body=$(git -C "$worktree" show "$3:$1" 2>/dev/null) || return 9
  else
    body=$(orch_read_retry 3 gh api "repos/$repo/contents/$1?ref=$3" -H "Accept: application/vnd.github.raw") || return 9
  fi
  v=$(value_in "$1" "$2" "$(awk -v f="$1" '{ print f "\t" $0 }' <<<"$body")") || return 1
  printf '%s\n' "${v%%$'\t'*}"
}

# const_check: the version-constant verdict for PR $pr ($who) against $base (read at $bref), for
# $consts (constants) whose file is in $touched; `check` and `constants` share it, differing only in
# where self_added and value_at read. Prints nothing (status 0) when none collides, or one `stale:`
# (status 3) or `unverified:` (status 9) line. A stale verdict is recorded in $sfile (with a PR).
const_check() {
  local sel=() mine="" mine_read="" chits=() f no re hit v ln mv hv rc rp rf rv m opens theirs tv
  while IFS=$'\t' read -r f no re; do
    [[ -n "$f" && " ${touched[*]} " == *" $f "* ]] || continue
    rc=0; grep -Eq -- "$re" </dev/null 2>/dev/null || rc=$?
    ((rc != 2)) || { echo "unverified: $(orch_state_dir "$repo")/version-constants line $no: grep -E rejects the regex $re"; return 9; }
    sel+=("$f"$'\t'"$re")
  done <<<"$consts"
  ((${#sel[@]})) || return 0
  # A recorded verdict: the value at the head, which no merge of the base can hide, decides.
  while read -r rp rf rv _; do
    [[ "$rp" == "$pr" ]] || continue
    for hit in "${sel[@]}"; do
      IFS=$'\t' read -r f re <<<"$hit"
      [[ "$f" == "$rf" ]] || continue
      rc=0; hv=$(value_at "$f" "$re" "$head") || rc=$?
      ((rc != 9)) || { echo "unverified: $f could not be read at ${head:0:9}"; return 9; }
      rc=0; mv=$(value_at "$f" "$re" "$bref") || rc=$?
      ((rc != 9)) || { echo "unverified: $f could not be read on $base"; return 9; }
      if [[ -z "$hv" ]] || le "$hv" "$rv" || { [[ -n "$mv" ]] && le "$hv" "$mv"; }; then
        # A dropped bump (#575): no line of the diff sets it and the head is off the recorded value
        # (reverted, or at the base's): the entry goes and the checks below judge the PR afresh.
        # At the recorded value it stays: a bump the base also made, which a rebase removed from
        # the PR's history, leaves just that.
        if [[ -n "$hv" && "$hv" != "$rv" ]]; then
          read_mine || return 9
          if ! value_in "$f" "$re" "$mine" >/dev/null; then
            if no_patch "$f" "$mine"; then echo "unverified: GitHub lists $f in PR $pr with no patch (a large diff), so whether the PR still sets the constant cannot be read"; return 9; fi
            forget "$pr" "$f"; continue
          fi
        fi
        # Dropping the bump to the base's value while the base is still at the recorded one stays
        # here: only a new bump above both, or deleting the line by hand, clears it.
        ln=""; [[ "$mv" != "$rv" ]] || ln=" (to drop the bump instead, delete the PR's line from $sfile by hand)"
        echo "stale: $who sets version constant $f to ${hv:-nothing} at ${head:0:9}, recorded stale at $rv ($base has ${mv:-none}); take a value above both and wait for a green run$ln"
        return 3
      fi
      forget "$pr" "$f"
    done
  done < <([[ ! -f "$sfile" ]] || cat "$sfile")
  read_mine || return 9
  for hit in "${sel[@]}"; do
    IFS=$'\t' read -r f re <<<"$hit"
    if hit=$(value_in "$f" "$re" "$mine"); then chits+=("$f"$'\t'"$re"$'\t'"$hit")
    elif no_patch "$f" "$mine"; then echo "unverified: GitHub lists $f in PR $pr with no patch (a large diff), so whether it sets a version constant cannot be read"; return 9
    # Not in the diff, but the PR's own commits set it and a merge of the base hides it (#554).
    # ENVIRON, not awk -v: -v would run escape processing on the regex (`\.` becomes `.`).
    elif v=$(F="$f" R="$re" awk -F'\t' '$1 == ENVIRON["F"] && $2 == ENVIRON["R"] { print $3; found = 1; exit } END { exit !found }' <<<"$hidden"); then
      chits+=("$f"$'\t'"$re"$'\t'"$v"$'\t'"its own commits at ${head:0:9}; a merge of $base hides it from the diff")
    fi
  done
  ((${#chits[@]})) || return 0
  for hit in "${chits[@]}"; do
    IFS=$'\t' read -r f re v ln <<<"$hit"
    rc=0; mv=$(value_at "$f" "$re" "$bref") || rc=$?
    ((rc != 9)) || { echo "unverified: $f could not be read on $base"; return 9; }
    if ((rc == 0)) && le "$v" "$mv"; then
      [[ -z "$pr" ]] || record "$pr" "$f" "$v"
      echo "stale: $who sets version constant $f to $v ($ln) and $base already has $mv; take the next value, merge $base in and wait for a green run"
      return 3
    fi
  done
  # Earlier non-draft open PRs on the same base whose files include a hit's file ("*": 100+ files,
  # the list is cut short) are read for their value. With no PR yet, every open one is earlier.
  opens=$(orch_read_retry 3 gh pr list --repo "$repo" --state open --base "$base" --limit 1000 --json number,isDraft,files,headRefName \
    --jq '.[] | select(.isDraft | not) | .number as $n | .headRefName as $h | if (.files | length) >= 100 then "\($n)\t*\t\($h)" else .files[] | "\($n)\t\(.path)\t\($h)" end') ||
    { echo "unverified: the open PRs could not be read"; return 9; }
  for m in $(W="$(printf '%s\n' "${chits[@]}" | cut -f1)" awk -F'\t' -v p="${pr:-1e18}" -v me="$selfbr" '
    BEGIN { split(ENVIRON["W"], l, "\n"); for (i in l) want[l[i]] = 1; want["*"] = 1 }
    $1 + 0 < p + 0 && ($2 in want) && ($3 != me || me == "") { print $1 }' <<<"$opens" | sort -nu); do
    theirs=$(added "$m") || { echo "unverified: the patch of PR $m could not be read"; return 9; }
    for hit in "${chits[@]}"; do
      IFS=$'\t' read -r f re v ln <<<"$hit"
      if ! tv=$(value_in "$f" "$re" "$theirs"); then
        if no_patch "$f" "$theirs"; then echo "unverified: GitHub lists $f in earlier open PR #$m with no patch (a large diff), so whether it sets the constant cannot be read"; return 9; fi
        continue
      fi
      tv=${tv%%$'\t'*}
      if le "$v" "$tv"; then
        [[ -z "$pr" ]] || record "$pr" "$f" "$v" "$m"
        echo "stale: $who sets version constant $f to $v ($ln), which earlier open PR #$m sets to $tv; after #$m merges, take the next value"
        return 3
      fi
    done
  done
}

# The shared manifests: the configured list, or the default one when none is configured.
default_manifests="package.json package-lock.json yarn.lock pnpm-lock.yaml Cargo.lock go.sum
  Gemfile.lock poetry.lock uv.lock libs.versions.toml schema.graphql schema.prisma"
manifests() {
  local cfg m
  cfg="$(orch_state_dir "$repo")/merge-manifests"
  if [[ -f "$cfg" || -n "${ORCHESTRATE_MERGE_MANIFESTS+set}" ]]; then
    {
      [[ ! -f "$cfg" ]] || cat "$cfg"
      printf '%s\n' "${ORCHESTRATE_MERGE_MANIFESTS:-}" | tr ',' '\n'
    } | clean
    return 0
  fi
  for m in $default_manifests; do printf '%s\n*/%s\n' "$m" "$m"; done
  printf '%s\n' '*.schema.json'
}

# protected_hits FILES -> each protected pattern (merge-sensitive or manifest) one of FILES matches.
# A `*` line (a file list cut short) counts as a hit: `300+ files`.
protected_hits() {
  local p f
  if grep -Fxq -- '*' <<<"$1"; then echo "300+ files"; return 0; fi
  while IFS= read -r p; do
    while IFS= read -r f; do
      [[ -n "$f" ]] || continue
      if matches "$p" "$f"; then printf '%s\n' "$p"; break; fi
    done <<<"$1"
  done < <({ patterns; manifests; } | awk '!seen[$0]++')
}

# matches PATTERN FILE
matches() {
  local p=$1 f=$2
  if [[ "$p" == */ ]]; then [[ "$f" == "$p"* ]]; else
    # shellcheck disable=SC2053  # the pattern is a glob on purpose
    [[ "$f" == $p ]]
  fi
}

repo=$(orch_repo "$repo")
sfile="$(orch_state_dir "$repo")/version-constants.stale" rfile="$(orch_state_dir "$repo")/version-constants.rivals"
selfbr="" hidden=""
if [[ "$cmd" == drift ]]; then
  # Read from the caller's fetched checkout; nothing is read from GitHub.
  mb=$(git -C "$worktree" merge-base HEAD "origin/$base" 2>/dev/null) &&
    dfiles=$(git -C "$worktree" diff --name-only --no-renames "$mb" "origin/$base" 2>/dev/null) ||
    { echo "unverified: could not diff origin/$base against its merge-base with HEAD in $worktree"; exit 9; }
  protected_hits "$dfiles"
  exit 0
fi
if [[ "$cmd" == constants ]]; then
  # Read from the caller's fetched checkout, before any base merge; only earlier open PRs come
  # from GitHub, and only when a constant's line is among the added ones.
  consts=$(constants)
  [[ -n "$consts" ]] || { echo "clear: no version constants configured"; exit 0; }
  who="PR $pr"; [[ -n "$pr" ]] || who="the branch of $worktree"
  bref="origin/$base"
  # The worktree's own open PR (queued after it was opened, no PR number yet) is not a rival.
  selfbr=$(git -C "$worktree" symbolic-ref -q --short HEAD 2>/dev/null || true)
  mb=$(git -C "$worktree" merge-base HEAD "$bref" 2>/dev/null) &&
    cfiles=$(git -C "$worktree" diff --name-only --no-renames "$mb" HEAD 2>/dev/null) &&
    head=$(git -C "$worktree" rev-parse HEAD 2>/dev/null) ||
    { echo "unverified: could not diff HEAD against its merge-base with $bref in $worktree"; exit 9; }
  touched=() kfiles=$(cut -f1 <<<"$consts" | awk '!seen[$0]++')
  while IFS= read -r f; do
    if grep -Fxq -- "$f" <<<"$cfiles"; then touched+=("$f"); fi
  done <<<"$kfiles"
  while read -r rp rf _; do
    if [[ -n "$pr" && "$rp" == "$pr" && " ${touched[*]-} " != *" $rf "* ]] && grep -Fxq -- "$rf" <<<"$kfiles"; then touched+=("$rf"); fi
  done < <([[ ! -f "$sfile" ]] || cat "$sfile")
  hidden=$(hidden_bumps) || { echo "${hidden##*$'\n'}"; exit 9; }
  while IFS=$'\t' read -r f re _; do
    [[ -z "$re" || " ${touched[*]-} " == *" $f "* ]] || touched+=("$f")
  done <<<"$hidden"
  if ((${#touched[@]} == 0)); then echo "clear: $who touches no version constant's file"; exit 0; fi
  vrc=0
  vout=$(const_check) || vrc=$?
  [[ -n "$vout" ]] || { echo "clear: $who sets no version constant that $base or an earlier open PR has"; exit 0; }
  echo "$vout"
  exit "$vrc"
fi
pats=$(patterns)
if [[ -z "$pats" ]]; then
  [[ "$cmd" == paths ]] || echo "clear: no merge-sensitive paths configured"
  exit 0
fi

files=$(orch_read_retry 3 gh api --paginate "repos/$repo/pulls/$pr/files?per_page=100" \
  --jq '.[] | .filename, (.previous_filename // empty)') ||
  { echo "unverified: the files of PR $pr could not be read"; exit 9; }
touched=()
while IFS= read -r p; do
  while IFS= read -r f; do
    [[ -n "$f" ]] || continue
    if matches "$p" "$f"; then touched+=("$p"); break; fi
  done <<<"$files"
done <<<"$pats"
# A recorded constant-stale verdict keeps the constant's file among the PR's paths (#449): once the
# base is merged in, the diff may no longer show it. An entry whose rival closed unmerged goes first
# (#555); so does a constant the PR's own commits set where a merge of the base hides it (#554).
[[ "$cmd" != check ]] || sweep_closed
while read -r rp rf _; do
  if [[ "$rp" == "$pr" && " ${touched[*]-} " != *" $rf "* ]] && grep -Fxq -- "$rf" <<<"$pats"; then touched+=("$rf"); fi
done < <([[ ! -f "$sfile" ]] || cat "$sfile")
consts=$(constants) who="PR $pr"
if [[ -n "$consts" ]]; then
  hidden=$(hidden_bumps) || { echo "${hidden##*$'\n'}"; exit 9; }
  while IFS=$'\t' read -r f re _; do
    [[ -z "$re" || " ${touched[*]-} " == *" $f "* ]] || touched+=("$f")
  done <<<"$hidden"
fi

if [[ "$cmd" == paths ]]; then
  for p in ${touched[@]+"${touched[@]}"}; do printf '%s\n' "$p"; done
  exit 0
fi
if ((${#touched[@]} == 0)); then echo "clear: PR $pr touches no merge-sensitive path"; exit 0; fi
list=$(IFS=,; echo "${touched[*]}")

# Read once: hidden_bumps already read it for a PR of 250+ commits (#582).
base=$(awk -F'\t' '$1 == "" && NF == 2 { print $2; exit }' <<<"$hidden")
[[ -n "$base" ]] || base=$(orch_read_retry 3 gh api "repos/$repo/pulls/$pr" --jq .base.ref) || true
[[ -n "$base" ]] || { echo "unverified: the base branch of PR $pr could not be read"; exit 9; }
vrc=0 bref=$base
vout=$(const_check) || vrc=$?
[[ -z "$vout" ]] || { echo "$vout"; exit "$vrc"; }
behind=$(orch_read_retry 3 gh api "repos/$repo/compare/$base...$head" --jq .behind_by) &&
  [[ "$behind" =~ ^[0-9]+$ ]] ||
  { echo "unverified: could not compare ${head:0:9} with $base"; exit 9; }
if ((behind == 0)); then
  echo "clear: PR $pr touches $list and its head contains $base"; exit 0
fi
# Only drift into the protected area makes it stale (#204): the files of the base's newer commits.
drift=$(orch_read_retry 3 gh api "repos/$repo/compare/$head...$base" \
  --jq 'if (.files | length) >= 300 then "*" else .files[] | .filename, (.previous_filename // empty) end') ||
  { echo "unverified: could not read the files $base changed since ${head:0:9}"; exit 9; }
hits=$(protected_hits "$drift")
if [[ -z "$hits" ]]; then
  echo "clear: PR $pr touches $list and is $behind commit(s) behind $base, which touch no protected path"
  exit 0
fi
stale="PR $pr touches merge-sensitive $list and is $behind commit(s) behind $base, which touch $(paste -sd, - <<<"$hits")"
if [[ -z "$check_cmd" ]]; then
  echo "stale: $stale; merge $base in and wait for a green run, or pass a merge-result check"
  exit 3
fi

# The merge-result check, in a throwaway detached worktree; the caller's checkout is not touched.
git -C "$worktree" rev-parse --git-dir >/dev/null 2>&1 ||
  { echo "unverified: $worktree is not a git checkout"; exit 9; }
tmp=$(mktemp -d "${TMPDIR:-/tmp}/merge-sensitive.XXXXXX")
cleanup() { git -C "$worktree" worktree remove --force "$tmp/wt" >/dev/null 2>&1 || true; rm -rf "$tmp"; }
trap cleanup EXIT
logf="$(orch_state_dir "$repo")/merge-sensitive-pr$pr.log"
if ! orch_git_net -C "$worktree" fetch -q origin "$base" >"$logf" 2>&1 ||
  ! orch_git_net -C "$worktree" fetch -q origin "$head" >>"$logf" 2>&1; then
  echo "unverified: could not fetch $base and ${head:0:9} into $worktree (see $logf)"; exit 9
fi
full=$(git -C "$worktree" rev-parse -q --verify "FETCH_HEAD^{commit}") && [[ "$full" == "$head"* ]] ||
  { echo "unverified: fetched head is not ${head:0:9}"; exit 9; }
basesha=$(git -C "$worktree" rev-parse -q --verify "refs/remotes/origin/$base^{commit}") ||
  { echo "unverified: origin/$base is not known in $worktree"; exit 9; }
git -C "$worktree" worktree add -q --detach "$tmp/wt" "$basesha" >>"$logf" 2>&1 ||
  { echo "unverified: could not create a temporary worktree (see $logf)"; exit 9; }
if ! git -C "$tmp/wt" -c commit.gpgsign=false merge -q --no-edit --no-ff "$full" >>"$logf" 2>&1; then
  echo "stale: $stale, and the merge result conflicts (see $logf)"; exit 3
fi
if ! (cd "$tmp/wt" && bash -c "$check_cmd") >>"$logf" 2>&1; then
  echo "stale: $stale, and the merge-result check failed (see $logf)"; exit 3
fi
echo "clear: $stale, but the merge-result check passed on ${basesha:0:9} + ${full:0:9}"
