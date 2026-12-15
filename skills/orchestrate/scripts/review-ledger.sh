#!/usr/bin/env bash
# Internal review ledger: the orchestrator's own review verdicts per PR (roles/review.md), newest
# last. The latest verdict is a merge gate (#206): anything but `ship` holds the PR on every merge
# path (pr-ready.sh SKIP `review:<verdict>`, pr-merge.sh exit 14, merge-queue.sh `held`) until a
# newer row says `ship`. The gate is one helper, orch_review_hold_of in _lib.sh.
# A repair session in flight (#212) is a state too: from `repair` until the repair ends, the PR
# never merges and `record --verdict ship` is refused, so a first pushed commit is never taken
# for the end of the repair.
#
# Usage: review-ledger.sh record   --pr N --verdict ship|fix-first|rethink [--head SHA] [--note TEXT]
#                                  [--findings FILE] [--repo OWNER/REPO]
#        review-ledger.sh check    --findings FILE [--verdict ship|fix-first|rethink]
#        review-ledger.sh fix      --pr N [--head SHA] [--note TEXT] [--repo OWNER/REPO]
#        review-ledger.sh repair   --pr N --session ID [--head SHA] [--note TEXT] [--repo R]
#        review-ledger.sh repaired --pr N [--session ID] [--head SHA] [--note TEXT] [--repo R]
#        review-ledger.sh settle   [--pr N] [--repo OWNER/REPO]
#        review-ledger.sh inflight [--pr N] [--repo OWNER/REPO]
#        review-ledger.sh latest   --pr N [--repo OWNER/REPO]
#        review-ledger.sh blocked  [--repo OWNER/REPO]
#        review-ledger.sh shipped  [--repo OWNER/REPO]
#        review-ledger.sh rounds   [--pr N] [--min K] [--repo OWNER/REPO]
#        review-ledger.sh list     [--pr N] [--repo OWNER/REPO]
#        review-ledger.sh delta    --pr N [--head SHA] [--repo OWNER/REPO]
#   record   append a verdict. A non-ship verdict also holds the PR (`hold.sh add --until
#            review-ship`) unless it is held already; `ship` releases a hold whose condition is
#            review-ship (`hold.sh release`) and leaves any other hold in place. `ship` is
#            refused (exit 6) while a repair is in flight on the PR.
#            --findings FILE: the reviewer's findings file. A ship verdict is then complete only
#            when it has an `input-meaning: changed|unchanged` line and, for `changed`, a
#            `## Callers of changed functions` section with at least one entry (#211). An
#            incomplete ship is recorded as verdict `incomplete`, which holds the PR, and exits 6.
#            With ORCHESTRATE_REVIEW_POST=comment (default off), the findings file is also posted
#            on the PR as a COMMENT review (`gh pr review --comment`; never approve or request
#            changes), with a hidden marker so the same PR, --head and verdict posts once. Whose
#            account posts it is gh's auth: point it at a bot (GH_TOKEN, or a gh shim) to post as
#            the bot. A failed post warns and leaves the exit code alone.
#   check    the header validation `record` runs on --findings, with no side effects: nothing is
#            written to the state dir, ledger, holds or GitHub, and --pr/--head are not needed.
#            Exit 0 when `record` would accept the findings' headers (--verdict defaults to ship;
#            only a ship verdict is checked, as in record), 6 with record's message when the
#            ship is incomplete, 4 when the file is unreadable. Run it when a review returns.
#   fix     a fix pass on the PR starts: append verdict `fixing` and hold it like a non-ship
#            verdict. Run it before the fix lane starts; only a newer `ship` lets the PR merge.
#   repair   a repair session was dispatched to the PR (cloud-dispatch.sh record --kind repair
#            runs it): append verdict `repairing` with the session id (the routine's trigger id)
#            and hold the PR like `fix`. It is in flight until a `repaired` row. The same session
#            again is a no-op; another while one is in flight is refused (exit 6).
#   repaired the repair ended (its run ended, or it posted its closing comment): append verdict
#            `repaired`, still not ship, so the final head needs a review before it merges. With
#            --session, refused (exit 6) when another session is the one in flight; with no
#            repair in flight it prints `no repair in flight: PR N` and appends nothing.
#   settle   for each repair in flight (of PR N), read the PR's comments since the dispatch: one
#            starting REPAIR-END or SUPERSEDED-CANDIDATE (briefs/repair.md) ends it as `repaired`.
#            Prints `settled #N session:ID <comment url>`, `inflight #N session:ID since:ISO`, or
#            `unknown #N session:ID comments unreadable` (then exit 7, after the others).
#   inflight local only: `pr  session  since` for every repair in flight (of PR N).
#   latest   the PR's newest row. Exit 3 when the PR has no verdict.
#   blocked  local only: `pr  verdict` for every PR whose latest verdict is not ship.
#   shipped  local only: `pr  head` for every PR whose latest verdict is ship recorded with --head.
#            The merge paths hold such a PR (`review:stale`) once its head moved past that head,
#            unless only GitHub-made update-branch merges came after it (orch_review_covers, #210).
#   rounds   local only: the fix rounds per PR (#257), one row per PR with at least one (with
#            --min K, at least K):  pr  rounds  since  hours  reviewed
#            rounds: its `fixing` and `repairing` rows; since: the first one's time; hours: whole
#            hours from then to now; reviewed: the head of its newest review verdict recorded with
#            --head (ship, fix-first, rethink or incomplete), `-` without one: re-review only the
#            delta from that head (../review-rounds.md).
#   list    local only: every row (of one PR with --pr).
#   delta    after a hand-made base merge (a conflict resolution), how far the PR's own change moved
#            (#444), between the reviewed head R (the latest verdict, which must be ship recorded
#            --head) and the current head H (--head, default the PR's head on GitHub), each against
#            its merge base with origin/BASE (the PR's base branch). `same`: R's change replayed onto
#            H's merge base (`git merge-tree --write-tree --merge-base`, git 2.40+) is exactly H's
#            tree; reship. Otherwise a line interdiff per changed file (=== <file>, then `diff` of
#            the lines each patch adds or removes, a changed line counted once; when those match but
#            sit elsewhere or in other context, the hunks with positions and context, one per hunk,
#            at least 1): `small <n>` when n <= ORCHESTRATE_DELTA_SMALL (default 10, base 10) and
#            the interdiff, for a delta review (roles/review.md); else `large` and the interdiff.
#            A different set of changed files, a differing binary file, or a change that does not
#            replay (older git) is `large` and a reason line. Never `small 0`. Git runs at the
#            repository's top (ORCHESTRATE_GIT_DIR, default .) with literal pathspecs; BASE and the
#            head are fetched as reship.sh does. Anything unreadable (no ship verdict or no --head
#            on it, the PR, a fetch, a commit, a merge base, an empty patch for a listed file)
#            prints `unverified: PR N: <why>` and exits 8, never `same`.
# The ledger is <state dir>/reviews.tsv, one row per verdict: iso  pr  verdict  head  note
# [session] (head and note `-` when not given; the session only on repairing and repaired rows).
# Rows are only appended; never edit the file by hand.
# Exit: 0 ok | 2 usage | 3 no verdict (latest) | 4 the ledger (check: the findings) could not be read
#       | 5 a write failed (ledger or hold) | 6 refused: a repair is in flight, or an incomplete
#       ship verdict (recorded as `incomplete`, which holds the PR; check records nothing)
#       | 7 settle: a PR's comments could not be read (its repair stays in flight)
#       | 8 delta: unverified (see delta)
set -euo pipefail
# This script's directory with no subshell or dirname process: every script start pays for it (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"
orch_gh_priority normal

usage() { orch_usage >&2; exit 2; }
cmd=${1:-}
case "$cmd" in
  record | check | fix | repair | repaired | settle | inflight | latest | blocked | shipped | rounds | list | delta) shift ;;
  -h | --help) orch_usage; exit 0 ;;
  *) usage ;;
esac
repo="" pr="" verdict="" head="" note="" session="" findings="" min=1
while (($#)); do
  case "$1" in
    --repo) repo=$2; shift 2 ;;
    --pr) pr=${2#\#}; shift 2 ;;
    --verdict) verdict=$2; shift 2 ;;
    --head) head=$2; shift 2 ;;
    --note) note=$2; shift 2 ;;
    --session) session=$2; shift 2 ;;
    --findings) findings=$2; shift 2 ;;
    --min) min=$2; shift 2 ;;
    *) echo "review-ledger.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done
case "$cmd" in
  record | fix | repair | repaired | latest) [[ "$pr" =~ ^[0-9]+$ ]] || usage ;;
  list | settle | inflight) [[ -z "$pr" || "$pr" =~ ^[0-9]+$ ]] || usage ;;
  rounds) [[ (-z "$pr" || "$pr" =~ ^[0-9]+$) && "$min" =~ ^[1-9][0-9]*$ ]] || usage ;;
  delta) [[ "$pr" =~ ^[0-9]+$ && "$head" =~ ^([0-9a-f]{7,40})?$ ]] || usage ;;
esac
if [[ "$cmd" == record || ( "$cmd" == check && -n "$verdict" ) ]]; then
  case "$verdict" in
    ship | fix-first | rethink) ;;
    *) echo "review-ledger.sh: --verdict must be ship, fix-first or rethink" >&2; exit 2 ;;
  esac
fi
[[ "$cmd" != repair || -n "$session" ]] || { echo "review-ledger.sh: repair needs --session" >&2; exit 2; }
[[ "$session" =~ ^[A-Za-z0-9_.:-]*$ ]] || { echo "review-ledger.sh: --session must be one word" >&2; exit 2; }
case "$cmd" in fix) verdict=fixing ;; repair) verdict=repairing ;; repaired) verdict=repaired ;; esac
[[ -z "$findings" || "$cmd" == record || "$cmd" == check ]] || usage
[[ "$cmd" != check || -n "$findings" ]] || usage
# Validated only for record: a bad global value must not turn `latest` into "ledger unreadable".
post=${ORCHESTRATE_REVIEW_POST:-off}
[[ "$cmd" != record ]] || case "$post" in off | comment) ;; *) echo "review-ledger.sh: ORCHESTRATE_REVIEW_POST must be off or comment" >&2; exit 2 ;; esac
small=${ORCHESTRATE_DELTA_SMALL:-10}
[[ "$cmd" != delta || "$small" =~ ^[0-9]{1,9}$ ]] || { echo "review-ledger.sh: ORCHESTRATE_DELTA_SMALL must be a whole number" >&2; exit 2; }

# incomplete_ship FILE -> why a ship verdict's findings file is incomplete, or nothing (#211): it
# must declare `input-meaning: changed|unchanged`; `changed` needs a callers section with an entry.
# The section starts at a `## Callers of changed functions` heading or (#443) a line that is only that
# label, optionally bold and with a trailing colon (`Callers of changed functions:`,
# `**Callers of changed functions:**`, `**Callers of changed functions**:`; indent and `- ` allowed;
# case-insensitive). It ends at the next Markdown heading or the next whole-line label (`**X:**`,
# `**X**:`, `X:`); a caller line with text after a colon (`- foo.sh:12: passes ms`) does not end it.
incomplete_ship() {
  awk '
    decl == "" && tolower($0) ~ /^[[:space:]*-]*input-meaning:/ {
      decl = tolower($0); sub(/.*input-meaning:[[:space:]]*/, "", decl); sub(/[^a-z].*/, "", decl)
    }
    /^#+[[:space:]]/ { insec = (tolower($0) ~ /^#+[[:space:]]+callers of changed functions/); if (insec) sec = 1; next }
    {
      line = tolower($0); sub(/^[[:space:]]+/, "", line); sub(/[[:space:]]+$/, "", line)
      bare = line; sub(/^-[[:space:]]+/, "", bare)
      if (bare ~ /^(\*\*)?callers of changed functions(:\*\*|\*\*:|:)?$/) { insec = 1; sec = 1; next }
      if (line ~ /^\*\*[^*]+:\*\*$/ || line ~ /^\*\*[^*]+\*\*:$/ || line ~ /^[^*:[:space:]-][^*:]*:$/) { insec = 0; next }
    }
    insec && $0 ~ /[^[:space:]]/ { callers++ }
    END {
      if (decl != "changed" && decl != "unchanged") print "no input-meaning: changed|unchanged line"
      else if (decl == "changed" && !sec) print "input meaning changed but no Callers of changed functions section; expected a \"## Callers of changed functions\" heading followed by at least one caller"
      else if (decl == "changed" && !callers) print "the Callers of changed functions section lists no caller"
    }' "$1"
}
# ship_headers_why FILE -> why a ship's findings are incomplete, or nothing; exit 4 when unreadable.
# The one validation `record` and `check` both run, so they cannot drift.
ship_headers_why() {
  [[ -f "$1" && -r "$1" ]] || { echo "error: could not read findings $1" >&2; exit 4; }
  incomplete_ship "$1"
}
if [[ "$cmd" == check ]]; then
  if [[ "${verdict:-ship}" == ship ]]; then
    why=$(ship_headers_why "$findings") || exit $?
    [[ -z "$why" ]] || { echo "error: incomplete ship: $why (roles/review.md)" >&2; exit 6; }
  fi
  echo "ok: the findings headers are complete"
  exit 0
fi
if [[ -n "$findings" && "$verdict" == ship ]]; then
  why=$(ship_headers_why "$findings") || exit $?
  [[ -z "$why" ]] || verdict=incomplete note="incomplete ship: $why${note:+; $note}"
fi

# Into variables, not $(...): every merge-path review check starts this script (#112).
orch_repo_into repo "$repo"
orch_state_dir_into file "$repo"
file+=/reviews.tsv
if [[ -e "$file" && ! ( -f "$file" && -r "$file" ) ]]; then
  echo "error: could not read $file" >&2; exit 4
fi

# rows [PR]: the ledger's well-formed rows (of PR), in file order.
rows() {
  [[ -f "$file" ]] || return 0
  awk -F'\t' -v pr="${1:-}" 'NF >= 5 && $2 ~ /^[0-9]+$/ && (pr == "" || $2 == pr)' "$file"
}
clean() { local s=${1//$'\t'/ }; s=${s//$'\n'/ }; echo "${s:--}"; }
# inflight [PR]: `pr  session  since` for each PR whose newest repairing/repaired row is repairing.
inflight() {
  rows "${1:-}" | awk -F'\t' '$3 == "repairing" { s[$2] = $6; t[$2] = $1; o[$2] = 1 } $3 == "repaired" { o[$2] = 0 }
    END { for (p in o) if (o[p]) print p "\t" (s[p] == "" ? "-" : s[p]) "\t" t[p] }' | sort -n
}
# append VERDICT [SESSION]: one row for $pr, with the session column only when given.
append() {
  printf '%s\t%s\t%s\t%s\t%s%s\n' "$(orch_iso "$(orch_now)")" "$pr" "$1" "$(clean "$head")" "$(clean "$note")" \
    "${2:+$'\t'$2}" >>"$file" || { echo "error: could not append to $file" >&2; exit 5; }
  echo "recorded: PR $pr $1${head:+ at $head}${2:+ session $2}"
}
# hold_after VERDICT: keep $pr's hold in step with the verdict just appended.
hold_after() {
  local hrc=0 hold
  hold=$(orch_hold_of "$repo" "$pr") || hrc=$?
  ((hrc != 2)) || { echo "error: the hold file could not be read; the verdict still gates PR $pr" >&2; exit 5; }
  if [[ "$1" == ship ]]; then
    if ((hrc == 0)) && [[ "$hold" == *" until:review-ship "* ]]; then
      "$here/hold.sh" release --repo "$repo" --pr "$pr" --note "review ship${head:+ at $head}" || exit 5
    elif ((hrc == 0)); then
      echo "still held: $hold"
    fi
  elif ((hrc == 0)); then
    echo "already held: $hold (kept; the verdict holds it too)"
  else
    "$here/hold.sh" add --repo "$repo" --pr "$pr" --until review-ship --reason "review $1${note:+: $(clean "$note")}" || exit 5
  fi
}

# post_review: post the findings file on the PR as a COMMENT review (never approve or request
# changes), marked so the same PR, head and verdict is posted once. A failed post only warns: the
# ledger row is the gate, the review is for people reading the PR.
post_review() {
  local mark body rc=0 revs
  [[ -f "$findings" && -r "$findings" ]] || { echo "warning: review not posted: could not read $findings" >&2; return 0; }
  mark="<!-- waaagh-review pr=$pr head=${head:--} verdict=$verdict -->"
  if [[ -n "$head" ]]; then
    revs=$(orch_read_retry 3 gh api "repos/$repo/pulls/$pr/reviews?per_page=100" </dev/null) || rc=$?
    if ((rc == 0)) && jq -e --arg m "$mark" 'type == "array" and any(.[]; (.body // "") | contains($m))' <<<"$revs" >/dev/null 2>&1; then
      echo "review already posted: PR $pr $verdict at $head"
      return 0
    fi
  fi
  body=$(mktemp "${TMPDIR:-/tmp}/waaagh-review.XXXXXX") || { echo "warning: review not posted: no temp file" >&2; return 0; }
  {
    # shellcheck disable=SC2016 # the backticks are Markdown, not expansions
    printf '**waaagh review**: `%s`%s\n\n' "$verdict" "${head:+ at \`$head\`}"
    head -c 60000 "$findings"
    printf '\n\n%s\n' "$mark"
  } >"$body"
  if gh pr review "$pr" --repo "$repo" --comment --body-file "$body" >/dev/null 2>&1; then
    echo "posted: review comment on PR $pr"
  else
    echo "warning: review not posted on PR $pr (gh pr review failed); the verdict is still recorded" >&2
  fi
  rm -f "$body"
}

# dgit ARGS: git at the repository's top, paths unquoted and every pathspec literal (#444).
dgit() { git -C "$top" -c core.quotePath=false --literal-pathspecs "$@"; }
# delta_patch FROM TO FILE: FILE's patch FROM..TO, the same whatever the user's diff config.
delta_patch() { dgit diff --no-color --no-ext-diff --no-textconv --no-renames --binary --src-prefix=a/ --dst-prefix=b/ "$1" "$2" -- "$3"; }
# delta_body [own]: a one-file patch without its file header (diff --git, index, ---, +++ before
# the first @@; mode lines stay), so a content line starting `-- ` or `++ ` is kept. With `own`,
# also without hunk headers and context: only the lines the patch adds or removes.
delta_body() {
  awk -v own="${1:-}" '/^diff --git / { h = 1; next } h && /^@@/ { h = 0 } h && /^(index |--- |\+\+\+ )/ { next }
    own != "" && !h && /^(@@| )/ { next } { print }'
}
# delta_count: changed lines in `diff` output, a changed line once (max of its two sides per hunk).
delta_count() {
  awk 'function span(s, b) { return split(s, b, ",") == 2 ? b[2] - b[1] + 1 : 1 }
    /^[0-9]/ { split($0, x, /[acd]/); op = substr($0, length(x[1]) + 1, 1); l = span(x[1]); r = span(x[2])
      if (op == "a") n += r; else if (op == "d") n += l; else n += (l > r ? l : r) }
    END { print n + 0 }'
}
unverified() { echo "unverified: PR $pr: $*"; exit 8; }
large() { printf 'large\n%s\n' "$*"; exit 0; }

case "$cmd" in
  delta)
    row=$(rows "$pr" | tail -n 1)
    [[ -n "$row" ]] || unverified "no review verdict recorded"
    IFS=$'\t' read -r _ _ dv dr _ <<<"$row"
    [[ "$dv" == ship ]] || unverified "the latest verdict is $dv, not ship"
    [[ "$dr" != - ]] || unverified "the ship verdict was recorded without --head"
    info=$("$here/gh-read.sh" --tries 3 --json -- api "repos/$repo/pulls/$pr" 2>/dev/null) || unverified "the PR could not be read"
    base=$(jq -r '.base.ref // empty' <<<"$info")
    [[ -n "$head" ]] || head=$(jq -r '.head.sha // empty' <<<"$info")
    [[ -n "$base" && -n "$head" ]] || unverified "the PR's base or head could not be read"
    gd=${ORCHESTRATE_GIT_DIR:-.}
    top=$(git -C "$gd" rev-parse --show-toplevel 2>/dev/null) || unverified "$gd is not in a git work tree"
    dgit fetch -q origin "+refs/heads/$base:refs/remotes/origin/$base" </dev/null >/dev/null 2>&1 || unverified "origin/$base could not be fetched into $top"
    dgit cat-file -e "$head^{commit}" 2>/dev/null || dgit fetch -q origin "refs/pull/$pr/head" </dev/null >/dev/null 2>&1 || true
    r=$(dgit rev-parse -q --verify "$dr^{commit}" 2>/dev/null) || unverified "the reviewed head ${dr:0:9} is not in $top"
    h=$(dgit rev-parse -q --verify "$head^{commit}" 2>/dev/null) || unverified "the head ${head:0:9} is not in $top"
    if [[ "$r" == "$h" ]]; then echo same; exit 0; fi
    mr=$(dgit merge-base "$r" "refs/remotes/origin/$base" 2>/dev/null) || unverified "${r:0:9} has no merge base with origin/$base"
    mh=$(dgit merge-base "$h" "refs/remotes/origin/$base" 2>/dev/null) || unverified "${h:0:9} has no merge base with origin/$base"
    # same: the reviewed change (mr..r) replayed onto the new base (mh) is exactly the new head's
    # tree. A conflict, a different tree or a git older than 2.40 (no --merge-base) is never same.
    tree=$(dgit merge-tree --write-tree --merge-base "$mr" "$mh" "$r" 2>/dev/null) || tree=""
    if [[ -n "$tree" && "${tree%%$'\n'*}" == "$(dgit rev-parse "$h^{tree}")" ]]; then echo same; exit 0; fi
    # The changed files of each side, NUL-separated and compared as hex: any name, any bytes.
    fr=$(dgit diff -z --name-only --no-renames "$mr" "$r" | od -An -tx1 | tr -d ' \n') || unverified "git diff ${mr:0:9}..${r:0:9} failed"
    fh=$(dgit diff -z --name-only --no-renames "$mh" "$h" | od -An -tx1 | tr -d ' \n') || unverified "git diff ${mh:0:9}..${h:0:9} failed"
    [[ "$fr" == "$fh" ]] || large "the PR changes a different set of files at ${r:0:9} and ${h:0:9}"
    n=0 inter=""
    while IFS= read -r -d '' f; do
      pa=$(delta_patch "$mr" "$r" "$f") || unverified "git diff of $f failed"
      pb=$(delta_patch "$mh" "$h" "$f") || unverified "git diff of $f failed"
      [[ -n "$pa" && -n "$pb" ]] || unverified "$f is listed as changed but its patch is empty"
      ba=$(delta_body <<<"$pa") bb=$(delta_body <<<"$pb")
      [[ "$ba" != "$bb" ]] || continue
      if grep -qE '^(GIT binary patch|Binary files )' <<<"$pa$pb"; then large "binary file $f differs"; fi
      d=$(diff <(delta_body own <<<"$pa") <(delta_body own <<<"$pb")) || true
      if [[ -n "$d" ]]; then
        n=$((n + $(delta_count <<<"$d"))) inter+="=== $f"$'\n'"$d"$'\n'
      else
        # The same lines in another place or context: the hunks with their positions and context,
        # counted as every line the patch adds or removes (they all moved; at least 1), never 0, and
        # those lines are shown too, so a moved block is read, not just its new position.
        d=$(diff <(printf '%s\n' "$ba") <(printf '%s\n' "$bb")) || true
        o=$(delta_body own <<<"$pb")
        m=$(grep -c '^[-+]' <<<"$o") || m=1
        n=$((n + m)) inter+="=== $f (same lines, other place or context)"$'\n'"$d"$'\n'"--- the lines that moved:"$'\n'"$o"$'\n'
      fi
    done < <(dgit diff -z --name-only --no-renames "$mr" "$r")
    [[ -n "$inter" ]] || large "every file's patch is the same, but the reviewed change does not replay onto ${mh:0:9} to ${h:0:9}'s tree (git merge-tree --merge-base needs git 2.40+)"
    if ((n <= 10#$small)); then printf 'small %s\n%s' "$n" "$inter"; else printf 'large\n%s' "$inter"; fi
    ;;
  latest)
    # One awk: rows' filter and the last row (#112); no ledger, no row.
    row=""
    [[ ! -f "$file" ]] || row=$(awk -F'\t' -v pr="$pr" 'NF >= 5 && $2 ~ /^[0-9]+$/ && (pr == "" || $2 == pr) { l = $0; n++ }
      END { if (n) print l }' "$file")
    [[ -n "$row" ]] || { echo "no verdict: PR $pr has no internal review recorded"; exit 3; }
    printf '%s\n' "$row"
    ;;
  # rows' filter in the same awk (#112); no ledger, nothing to print.
  blocked) [[ ! -f "$file" ]] || awk -F'\t' 'NF >= 5 && $2 ~ /^[0-9]+$/ { v[$2] = $3 }
      END { for (p in v) if (v[p] != "ship") print p "\t" v[p] }' "$file" | sort -n ;;
  shipped) [[ ! -f "$file" ]] || awk -F'\t' 'NF >= 5 && $2 ~ /^[0-9]+$/ { v[$2] = $3; h[$2] = $4 }
      END { for (p in v) if (v[p] == "ship" && h[p] != "-") print p "\t" h[p] }' "$file" | sort -n ;;
  list) rows "$pr" ;;
  rounds)
    rows "$pr" | awk -F'\t' -v min="$min" '
      $3 == "fixing" || $3 == "repairing" { n[$2]++; if (!($2 in t)) t[$2] = $1 }
      $3 ~ /^(ship|fix-first|rethink|incomplete)$/ && $4 != "-" { h[$2] = $4 }
      END { for (p in n) if (n[p] >= min) print p "\t" n[p] "\t" t[p] "\t" (p in h ? h[p] : "-") }' | sort -n |
      jq -Rr --argjson now "$(orch_now)" 'split("\t") | (try (.[2] | fromdateiso8601) catch $now) as $t
        | [.[0], .[1], .[2], (([$now - $t, 0] | max) / 3600 | floor | tostring), .[3]] | @tsv'
    ;;
  inflight) inflight "$pr" ;;
  record | fix)
    fl=""
    [[ "$verdict" != ship ]] || fl=$(inflight "$pr")
    if [[ -n "$fl" ]]; then
      IFS=$'\t' read -r _ fs ft <<<"$fl"
      echo "refused: a repair is in flight on PR $pr (session $fs since $ft); record ship only after it ends (review-ledger.sh settle or repaired)" >&2
      exit 6
    fi
    append "$verdict"
    hold_after "$verdict"
    [[ "$cmd" != record || -z "$findings" || "$post" != comment ]] || post_review
    if [[ "$verdict" == incomplete ]]; then
      echo "error: $note (roles/review.md); PR $pr stays held" >&2; exit 6
    fi
    ;;
  repair)
    fl=$(inflight "$pr")
    if [[ -n "$fl" ]]; then
      IFS=$'\t' read -r _ fs ft <<<"$fl"
      if [[ "$fs" == "$session" ]]; then echo "already in flight: PR $pr session $fs since $ft"; exit 0; fi
      echo "refused: a repair is in flight on PR $pr (session $fs since $ft); end it first (review-ledger.sh repaired)" >&2
      exit 6
    fi
    append repairing "$session"
    hold_after repairing
    ;;
  repaired)
    fl=$(inflight "$pr")
    [[ -n "$fl" ]] || { echo "no repair in flight: PR $pr"; exit 0; }
    IFS=$'\t' read -r _ fs _ <<<"$fl"
    if [[ -n "$session" && "$session" != "$fs" ]]; then
      echo "refused: the repair in flight on PR $pr is session $fs, not $session" >&2
      exit 6
    fi
    append repaired "$fs"
    hold_after repaired
    ;;
  settle)
    src=0 fl=$(inflight "$pr")
    while IFS=$'\t' read -r p fs ft; do
      [[ -n "$p" ]] || continue
      url="" rc=0
      com=$(orch_read_retry 3 gh api "repos/$repo/issues/$p/comments?per_page=100&since=$ft" </dev/null) || rc=$?
      ((rc != 0)) || url=$(jq -r --arg t "$ft" '
        if type != "array" then error("not a list") else
          [.[] | select((.created_at // "") >= $t)
           | select((.body // "") | test("^\\s*(REPAIR-END|SUPERSEDED-CANDIDATE)")) | (.html_url // "-")]
          | first // "" end' <<<"$com" 2>/dev/null) || rc=1
      if ((rc != 0)); then echo "unknown #$p session:$fs comments unreadable"; src=7; continue; fi
      if [[ -z "$url" ]]; then echo "inflight #$p session:$fs since:$ft"; continue; fi
      pr=$p head="" note="closing comment $url"
      append repaired "$fs" >/dev/null
      hold_after repaired </dev/null >/dev/null
      echo "settled #$p session:$fs $url"
    done <<<"$fl"
    exit "$src"
    ;;
esac
