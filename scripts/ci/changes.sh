#!/usr/bin/env bash
# Which parts of CI a change needs, decided inside each job as its first step (not in a separate
# `changes` job: `needs:` would put a whole job in front of `test`, the critical path). A job that
# skips its steps still reports success, so required checks stay green.
#
#   EVENT=pull_request scripts/ci/changes.sh   # PR checkout (fetch-depth: 2): diffs HEAD^1..HEAD
#   scripts/ci/changes.sh --stdin < paths      # classify a list of paths (tests, prepush.sh)
#
# Prints and appends to $GITHUB_OUTPUT:
#   rust=true|false     the Rust jobs' steps (ci.yml's `check`)
#   scripts=true|false  the plugin's suites (test.yml's `scripts`)
#   tla=true|false      TLC on the TLA+ safety configs (docs/verification.md)
#   loom=true|false     the loom model tests
#   kani=<crates>       the crates whose Kani harnesses to run (space-separated; empty: none)
# The first four come from ci-verdict.toml, through scripts/ci/verdict.sh: a pull request runs what
# its files need, anything else (push to main, dispatch) everything, and so does a file no rule
# covers. Fails safe: if the plan can't be made (no binary, no download, a bad config, no base
# commit), everything runs, with a warning.
# Kani is the exception, read from the sources here: a PR never names a crate, a push names those its
# last commit changed, a dispatch every crate with harnesses, and no workflow runs it.
set -euo pipefail
cd "$(dirname "$0")/../.."

checks=(rust scripts tla loom)
# Outside target/, which the Rust jobs' cache saves.
export PINNED_DIR=${PINNED_DIR:-${RUNNER_TEMP:+$RUNNER_TEMP/tools}}

# Every crate with Kani harnesses: what a dispatch re-checks.
kani_crates() {
  local dir
  for dir in crates/*/src apps/*/src; do
    if grep -rqsE 'cfg\(.*\bkani\b' "$dir"; then dir=${dir%/src}; echo "${dir##*/}"; fi
  done
}

# The crates with Kani harnesses whose sources the paths on stdin change, space-separated.
kani_of() {
  local path kani=""
  while IFS= read -r path; do
    if [[ "$path" =~ ^(crates|apps)/([^/]+)/src/ ]] && grep -rqsE 'cfg\(.*\bkani\b' "${path%%/src/*}/src"; then
      [[ " $kani " == *" ${BASH_REMATCH[2]} "* ]] || kani="${kani:+$kani }${BASH_REMATCH[2]}"
    fi
  done
  echo "$kani"
}

# The plan's lines, one per check in order, or every check true when ci-verdict can't answer. Its
# own GITHUB_OUTPUT is off: this script writes the answer once, kani included.
plan() {
  local out want="" c args=()
  for c in "${checks[@]}"; do
    args+=(--check "$c")
    want+="$c=(true|false)"$'\n'
  done
  if out=$(GITHUB_OUTPUT='' scripts/ci/verdict.sh plan "$@" "${args[@]}") && [[ "$out"$'\n' =~ ^${want}$ ]]; then
    echo "$out"
  else
    echo "::warning title=plan failed::ci-verdict couldn't plan this change, so every check runs" >&2
    for c in "${checks[@]}"; do echo "$c=true"; done
  fi
}

# --no-renames: a rename is listed at its old path too (ci-verdict diffs the same way).
changed() { git -c core.quotePath=false diff --name-only --no-renames HEAD^1 HEAD; }

if [[ "${1:-}" == --stdin ]]; then
  paths=$(grep -v '^$' || true)
  # No paths, nothing to plan (scripts/prepush.sh with nothing changed). In CI an empty change runs
  # everything: ci-verdict decides that.
  if [[ -z "$paths" ]]; then
    printf '%s=false\n' "${checks[@]}"
    echo kani=
    exit
  fi
  printf '%s\nkani=%s\n' "$(plan --paths - <<<"$paths")" "$(kani_of <<<"$paths")"
  exit
fi

case "${EVENT:-}" in
  pull_request) kani= ;;
  push)
    # A new repository's first commit has no parent: everything in it is new.
    if git rev-parse -q --verify HEAD^1 >/dev/null; then
      kani=$(changed | kani_of) || kani=$(kani_crates | paste -sd' ' -)
    else
      kani=$(git ls-files | kani_of)
    fi
    ;;
  *_dispatch) kani=$(kani_crates | paste -sd' ' -) ;;
  *) kani= ;;
esac
out=$(printf '%s\nkani=%s\n' "$(plan)" "$kani")
echo "$out"
[[ -z "${GITHUB_OUTPUT:-}" ]] || echo "$out" >>"$GITHUB_OUTPUT"
