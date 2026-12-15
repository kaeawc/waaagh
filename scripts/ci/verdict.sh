#!/usr/bin/env bash
# CI's plan, from ci-verdict.toml, with the pinned ci-verdict (scripts/ci/pinned-binary.sh). A copy of
# tinkworks/mek's, without its `result`: ci.yml's jobs aren't named as the checks yet, so
# scripts/ci/result.sh still judges them.
#
#   scripts/ci/verdict.sh plan [--check NAME]...                 # one line of JSON, or NAME=true|false per --check
#   scripts/ci/verdict.sh plan --paths FILE|- [--check NAME]...  # for a list of paths, whatever the event
#
# A pull request's checkout is the merge commit (fetch-depth: 2), so its change is HEAD^1..HEAD. Any
# other event runs every check. Jobs don't call this directly: scripts/ci/changes.sh does, and runs
# everything when it fails.
#
# Env: EVENT (github.event_name), PINNED_DIR (where the binary goes; default target/tools).
set -euo pipefail
cd "$(dirname "$0")/../.."

bin=$(scripts/ci/pinned-binary.sh tinkworks/ci-verdict)

plan() {
  if [[ "${1:-}" == --paths ]]; then
    "$bin" plan "$@"
  elif [[ "${EVENT:-}" == pull_request ]]; then
    "$bin" plan --base HEAD^1 "$@"
  else
    "$bin" plan --all "$@"
  fi
}

case "${1:-}" in
  plan)
    shift
    plan "$@"
    ;;
  *)
    echo "usage: scripts/ci/verdict.sh plan [--paths FILE|-] [--check NAME]..." >&2
    exit 2
    ;;
esac
