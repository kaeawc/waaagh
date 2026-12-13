#!/usr/bin/env bash
# Judges Cargo.lock with the pinned lock-rules binary (scripts/ci/pinned-binary.sh). Compiles nothing.
#
#   scripts/ci/lock-rules.sh [base]     base: the commit to compare with (default: HEAD^1)
#
# The default suits CI (fetch-depth: 2): a pull request's merge commit against main, or a push
# against the commit before it. Locally, pass `origin/main`.
#
# - Shows what the change did to Cargo.lock, and fails when a crate's checksum changed under the same
#   version, which cargo-deny doesn't look for. A new duplicate or source only warns: cargo-deny
#   judges those (deny.toml).
#
# Nothing else checks Cargo.lock this way, so when the change touches Cargo.lock a download that fails
# after its retries fails the job (an infrastructure failure: rerun it). A change that doesn't touch
# Cargo.lock skips the step before downloading anything, so a failed download can't fail it. When the
# base can't be resolved (a shallow checkout without it) the check runs.
set -euo pipefail
cd "$(dirname "$0")/../.."

base=${1:-HEAD^1}
if git rev-parse --verify --quiet "$base^{commit}" >/dev/null && git diff --quiet "$base" HEAD -- Cargo.lock; then
  echo "lock-rules: Cargo.lock is unchanged since $base, skipped"
  exit 0
fi

bin=$(scripts/ci/pinned-binary.sh tinkworks/lock-rules) || {
  rc=$?
  [[ $rc == 3 ]] || exit "$rc"
  echo "::error title=lock-rules didn't run::infrastructure failure, not your change: could not download lock-rules, so Cargo.lock wasn't checked. Rerun this job"
  exit 1
}

failed=0
args=(--base "$base" --warn duplicate --warn source)
[[ -z "${GITHUB_ACTIONS:-}" ]] || args+=(--github)

# A repository's first commit has nothing to compare with. Read HEAD first: in a pipeline, git failing
# would look like a first commit.
head=$(git cat-file -p HEAD)
if [[ $# -gt 0 || "${head%%$'\n\n'*}" == *$'\nparent '* ]]; then
  "$bin" "${args[@]}" || failed=1
fi
exit "$failed"
