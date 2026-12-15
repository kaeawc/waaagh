#!/usr/bin/env bash
# The local pre-push check (#642): runs only what the pushed commits affect, under a total cap.
# dev/test.sh takes 6 to 8 minutes; this takes seconds for a push that touches one script.
#
# Usage: dev/pre-push.sh [REMOTE [URL]]   (git's pre-push hook arguments; the ref lines on stdin)
# Install: git config core.hooksPath dev/githooks   (dev/githooks/pre-push runs this script)
# Stdin: git's lines "<local ref> <local sha> <remote ref> <remote sha>", one per pushed ref. A
#   deleted ref is skipped. The range of a ref is <merge base with the remote sha>..<local sha>; a
#   new branch is measured from its merge base with <REMOTE>/HEAD, else <REMOTE>/main.
# For each pushed commit, under one total cap (default 120 s):
#   1. skip   the commit's tree already passed this check here (the fingerprint cache), or
#             `validate.sh check` has an independent PASS receipt for the checkout (the pushed
#             commit is HEAD and the tracked tree is clean) and $WAAAGH_PREPUSH_VALIDATE_CMD
#   2. shellcheck -S warning -x on the changed .sh files (and gh-shim/gh, dev/githooks/*)
#   3. models/stale-guard.sh over the range, with the range's commit messages as the PR body, so a
#      `model-unaffected: <reason>` line in a commit message works as it does in a PR body
#   4. models/check-all.sh --dir D --max-seconds 30 for each model directory whose covered script
#      (models/coverage.tsv) or files changed; configurations over 30 s are left to CI. No
#      tla2tools.jar (or no java) and no MODELS_CHECK_CMD: prints "skipped"
#   5. dev/test.sh on the bats files of the changed scripts: X.sh in skills/orchestrate/scripts
#      maps to X*.bats there, dev/X.sh to dev-X*.bats, models/*.sh to models.bats, and a changed
#      .bats file runs itself
#   6. the lane-safety corpus gate when lane-safety changed (its scripts, lane-safety.md,
#      dev/lane-safety-ast-diff.sh or testdata/lane-safety/): the spec lint (dev/lane-safety-spec.sh,
#      #640: the contract's examples are corpus rows the hook agrees with), the replay
#      (dev/lane-safety-corpus.sh, #639) and its AST cross-check (dev/lane-safety-ast-diff.sh, #641),
#      which prints "skipped" without shfmt; one not there yet prints "skipped"
# Each step gets the time left. A step still running at the cap is stopped and, like the steps
# not started, deferred: the push passes and the deferred steps are listed (CI runs them). A failed
# step fails the push. A tree passes into the cache only when every step ran and passed.
# The checks run in the checkout when the pushed commit is HEAD and the tracked tree is clean,
# else in a temporary detached worktree of the pushed commit.
# Env: WAAAGH_PREPUSH=skip            skip every check (the escape)
#      WAAAGH_PREPUSH_CAP             the total cap in seconds (default 120)
#      WAAAGH_PREPUSH_CACHE           the fingerprint cache (default <git common dir>/waaagh-prepush)
#      WAAAGH_PREPUSH_VALIDATE_CMD    the command whose validate.sh receipt skips (default dev/test.sh)
#      TLA2TOOLS, MODELS_CHECK_CMD    as for models/check-all.sh; BATS as for dev/test.sh
# Exit: 0 passed, skipped or deferred | 1 a check failed | 2 usage
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)

case "${1:-}" in
  -h | --help) awk 'NR == 1 { next } /^#/ { print; next } { exit }' "$0"; exit 0 ;;
  -*) echo "pre-push.sh: unknown argument: $1" >&2; exit 2 ;;
esac
remote=${1:-origin}

if [[ "${WAAAGH_PREPUSH:-}" == skip ]]; then
  echo "pre-push: skipped (WAAAGH_PREPUSH=skip)"
  exit 0
fi
cap=${WAAAGH_PREPUSH_CAP:-120}
[[ "$cap" =~ ^[1-9][0-9]*$ ]] || { echo "pre-push.sh: WAAAGH_PREPUSH_CAP needs a positive number of seconds" >&2; exit 2; }
deadline=$((SECONDS + cap))
cache=${WAAAGH_PREPUSH_CACHE:-}
if [[ -z "$cache" ]]; then
  common=$(git -C "$root" rev-parse --git-common-dir)
  [[ "$common" == /* ]] || common=$root/$common
  cache=$common/waaagh-prepush
fi
vcmd=${WAAAGH_PREPUSH_VALIDATE_CMD:-dev/test.sh}
zero=0000000000000000000000000000000000000000

work=$(mktemp -d)
wts=()
cleanup() {
  local w
  for w in ${wts[@]+"${wts[@]}"}; do git -C "$root" worktree remove --force "$w" >/dev/null 2>&1 || true; done
  rm -rf "$work"
}
trap cleanup EXIT

failed=() deferred=() skipped=()

# run_step NAME DIR CMD...: CMD in DIR, in its own process group, until it ends or the cap. Its
# output is printed indented. Sets nothing; records the step in failed or deferred.
run_step() {
  local name=$1 dir=$2 pid rc=0 cut=0
  shift 2
  : >"$work/step.out"
  if ((SECONDS >= deadline)); then deferred+=("$name"); echo "  $name: deferred (cap reached)"; return 0; fi
  set -m
  (cd "$dir" && exec "$@") >"$work/step.out" 2>&1 </dev/null &
  pid=$!
  set +m
  while kill -0 "$pid" 2>/dev/null; do
    if ((SECONDS >= deadline)); then
      cut=1
      kill -TERM -- "-$pid" 2>/dev/null || true
      sleep 1
      kill -KILL -- "-$pid" 2>/dev/null || true
      break
    fi
    sleep 0.2
  done
  wait "$pid" 2>/dev/null || rc=$?
  sed 's/^/    /' "$work/step.out"
  if ((cut)); then
    deferred+=("$name (stopped at the cap)")
    echo "  $name: deferred (stopped at the ${cap} s cap)"
  elif ((rc != 0)); then
    failed+=("$name")
    echo "  $name: FAIL (exit $rc)"
  else
    echo "  $name: ok"
  fi
}

# The base of a pushed ref's range, or nothing (then every file of the commit counts as changed).
range_base() {
  local lsha=$1 rsha=$2 b
  if [[ "$rsha" != "$zero" ]] && git -C "$root" cat-file -e "$rsha^{commit}" 2>/dev/null &&
    b=$(git -C "$root" merge-base "$rsha" "$lsha" 2>/dev/null); then
    echo "$b"; return 0
  fi
  for b in "refs/remotes/$remote/HEAD" "refs/remotes/$remote/main"; do
    git -C "$root" rev-parse -q --verify "$b^{commit}" >/dev/null || continue
    git -C "$root" merge-base "$b" "$lsha" 2>/dev/null && return 0
  done
  return 0
}

check_ref() {
  local lref=$1 lsha=$2 rsha=$3 tree base src head changed f d stem model script mdir jar
  tree=$(git -C "$root" rev-parse "$lsha^{tree}")
  echo "pre-push: $lref ${lsha:0:12} (tree ${tree:0:12})"

  # 1. A tree that already passed here, or a validated checkout.
  if [[ -f "$cache/pass/$tree" ]]; then
    echo "  skip: this tree passed the pre-push check before ($cache/pass/${tree:0:12}...)"
    return 0
  fi
  head=$(git -C "$root" rev-parse -q --verify HEAD || true)
  local in_place=no
  [[ "$head" == "$lsha" && -z "$(git -C "$root" status --porcelain --untracked-files=no)" ]] && in_place=yes
  if [[ "$in_place" == yes ]] && command -v jq >/dev/null 2>&1 &&
    v=$("$root/skills/orchestrate/scripts/validate.sh" check --dir "$root" --cmd "$vcmd" 2>/dev/null); then
    echo "  skip: validate.sh has a PASS for this tree ($v)"
    return 0
  fi

  base=$(range_base "$lsha" "$rsha")
  if [[ -n "$base" ]]; then
    changed=$(git -C "$root" diff --name-only --no-renames "$base" "$lsha")
  else
    echo "  no base found on $remote: every file of the commit counts as changed"
    changed=$(git -C "$root" ls-tree -r --name-only "$lsha")
  fi
  if [[ -z "$changed" ]]; then echo "  nothing changed"; return 0; fi
  if [[ "$in_place" == yes ]]; then
    src=$root
  else
    src=$work/wt-${lsha:0:12}
    git -C "$root" worktree add -q --detach "$src" "$lsha" >/dev/null 2>&1 ||
      { failed+=("worktree of ${lsha:0:12}"); echo "  could not check out ${lsha:0:12} to check it"; return 0; }
    wts+=("$src")
    echo "  checking a temporary worktree of ${lsha:0:12} (it is not the clean HEAD)"
  fi
  # Only files that exist in the pushed commit (a deleted script has nothing to check).
  local present=()
  while IFS= read -r f; do [[ -z "$f" || ! -f "$src/$f" ]] || present+=("$f"); done <<<"$changed"

  # 2. shellcheck on the changed shell files.
  local sh=()
  for f in ${present[@]+"${present[@]}"}; do
    case "$f" in *.sh | skills/orchestrate/scripts/gh-shim/gh | dev/githooks/*) sh+=("$f") ;; esac
  done
  if ((${#sh[@]} == 0)); then
    echo "  shellcheck: no shell file changed"
  elif ! command -v shellcheck >/dev/null 2>&1; then
    skipped+=("shellcheck"); echo "  shellcheck: skipped (shellcheck not found)"
  else
    run_step "shellcheck (${#sh[@]} file(s))" "$src" shellcheck -S warning -x "${sh[@]}"
  fi

  # 3. The stale-model guard, with the range's commit messages as the body.
  if [[ -n "$base" && -x "$src/models/stale-guard.sh" ]]; then
    git -C "$root" log --format=%B "$base..$lsha" >"$work/body"
    run_step "stale-guard" "$src" models/stale-guard.sh --root "$root" --coverage "$src/models/coverage.tsv" \
      --base "$base" --head "$lsha" --body-file "$work/body"
  else
    echo "  stale-guard: no base or no models/stale-guard.sh"
  fi

  # 4. The models of the changed scripts, or of changed model files.
  local models=()
  if [[ -r "$src/models/coverage.tsv" ]]; then
    while IFS=$'\t' read -r model script _; do
      [[ -z "${model:-}" || "$model" == \#* || -z "${script:-}" ]] && continue
      mdir=${model%/}
      if grep -Fxq -- "$script" <<<"$changed" || M="$mdir" awk 'index($0, ENVIRON["M"] "/") == 1 { f = 1 } END { exit !f }' <<<"$changed"; then
        [[ " ${models[*]-} " == *" $mdir "* ]] || models+=("$mdir")
      fi
    done <"$src/models/coverage.tsv"
  fi
  if ((${#models[@]} == 0)); then
    echo "  models: none affected"
  else
    jar=${TLA2TOOLS:-$src/.tools/tla-1.8.0/tla2tools.jar}
    if [[ -z "${MODELS_CHECK_CMD:-}" ]] && { [[ ! -r "$jar" ]] || ! command -v java >/dev/null 2>&1; }; then
      skipped+=("models"); echo "  models (${models[*]}): skipped (no tla2tools.jar or no java; set TLA2TOOLS)"
    else
      for d in "${models[@]}"; do
        run_step "models $d" "$src" models/check-all.sh --root "$src" --dir "$d" --max-seconds 30 --timeout "$((cap + 10))"
        while IFS= read -r f; do deferred+=("$f (over 30 s)"); done < <(awk '/^skip / { print $NF }' "$work/step.out")
      done
    fi
  fi

  # 5. The bats files of the changed scripts.
  local suites=() s
  add_suite() { [[ " ${suites[*]-} " == *" $1 "* ]] || suites+=("$1"); }
  for f in ${present[@]+"${present[@]}"}; do
    case "$f" in
      skills/orchestrate/scripts/*.bats) add_suite "$f"; continue ;;
      skills/orchestrate/scripts/*/*) continue ;;
      skills/orchestrate/scripts/*.sh) stem=${f##*/}; stem=${stem%.sh}; d=skills/orchestrate/scripts/$stem ;;
      dev/*/*) continue ;;
      dev/*.sh) stem=${f##*/}; stem=${stem%.sh}; d=skills/orchestrate/scripts/dev-$stem ;;
      models/*/*) continue ;;
      models/*.sh) d=skills/orchestrate/scripts/models ;;
      *) continue ;;
    esac
    local n=0
    for s in "$src/$d"*.bats; do [[ -f "$s" ]] || continue; add_suite "${s#"$src"/}"; n=$((n + 1)); done
    ((n)) || echo "  bats: no ${d##*/}*.bats for $f (CI runs every suite)"
  done
  if ((${#suites[@]} == 0)); then
    echo "  bats: no suite affected"
  elif ! command -v "${BATS:-bats}" >/dev/null 2>&1; then
    skipped+=("bats"); echo "  bats: skipped (bats not found)"
  else
    run_step "bats (${suites[*]##*/})" "$src" dev/test.sh "${suites[@]}"
  fi

  # 6. The lane-safety corpus gate.
  if grep -Eq '^(skills/orchestrate/scripts/lane-safety[^/]*\.sh|skills/orchestrate/lane-safety\.md|dev/lane-safety-ast-diff\.sh|testdata/lane-safety/.*)$' <<<"$changed"; then
    if [[ -x "$src/dev/lane-safety-spec.sh" ]]; then
      run_step "lane-safety spec" "$src" dev/lane-safety-spec.sh
    else
      echo "  lane-safety spec: skipped (no dev/lane-safety-spec.sh, #640)"
    fi
    if [[ -x "$src/dev/lane-safety-corpus.sh" ]]; then
      run_step "lane-safety corpus" "$src" dev/lane-safety-corpus.sh
    else
      echo "  lane-safety corpus: skipped (no dev/lane-safety-corpus.sh yet, #639)"
    fi
    # shfmt is optional here (CI pins it): without it the cross-check is skipped with a notice.
    if [[ -x "$src/dev/lane-safety-ast-diff.sh" ]] && command -v "${SHFMT:-shfmt}" >/dev/null 2>&1; then
      run_step "lane-safety AST cross-check" "$src" dev/lane-safety-ast-diff.sh
    elif [[ -x "$src/dev/lane-safety-ast-diff.sh" ]]; then
      echo "  lane-safety AST cross-check: skipped (shfmt not found)"
    fi
  fi

  if ((${#failed[@]} == 0 && ${#deferred[@]} == 0 && ${#skipped[@]} == 0)); then
    mkdir -p "$cache/pass" && printf '%s\n' "$lsha" >"$cache/pass/$tree" || true
  fi
}

refs=0
while read -r lref lsha rref rsha; do
  [[ -n "${lsha:-}" ]] || continue
  refs=$((refs + 1))
  if [[ "$lsha" == "$zero" ]]; then echo "pre-push: $rref deleted; nothing to check"; continue; fi
  check_ref "$lref" "$lsha" "${rsha:-$zero}"
done

wall=$((SECONDS + cap - deadline))
if ((${#failed[@]})); then
  echo "pre-push: FAIL in ${wall}s: ${failed[*]}" >&2
  echo "pre-push: fix it, or push with WAAAGH_PREPUSH=skip (CI still runs everything)" >&2
  exit 1
fi
if ((${#deferred[@]})); then
  echo "pre-push: passed in ${wall}s; deferred to CI:"
  printf '  - %s\n' "${deferred[@]}"
  exit 0
fi
echo "pre-push: passed in ${wall}s ($refs ref(s))$( ((${#skipped[@]} == 0)) || echo "; skipped: ${skipped[*]}")"
