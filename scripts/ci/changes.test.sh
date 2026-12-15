#!/usr/bin/env bash
# Tests for changes.sh. The table: each row is one expected output line (key=value), then the changed
# paths, planned by the pinned ci-verdict from ci-verdict.toml (downloaded once into target/tools, or
# $PINNED_DIR). The events, Kani and the fail-safe run in a throwaway repository against a fake
# `curl` and a fake ci-verdict: no network.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
fail=0
# One line per check, as changes.sh prints them, without ci-verdict's reasons.
check() {
  local want=$1
  shift
  local got
  got=$(printf '%s\n' "$@" | "$here/changes.sh" --stdin 2>/dev/null | grep "^${want%%=*}=" || true)
  if [[ "$got" != "$want" ]]; then
    echo "FAIL: $* -> $got, want $want" >&2
    fail=1
  fi
}
check rust=false docs/ci.md
check scripts=false docs/ci.md
check scripts=false docs/ci.md NOTES.md LICENSE
check rust=false NOTES.md LICENSE-FSL.md
check rust=true CONTRIBUTING.md
check rust=true fly.toml
check rust=true .github/workflows/deploy.yml
check scripts=true .github/workflows/deploy.yml
check rust=false skills/orchestrate/SKILL.md hooks/hooks.json models/README.md .mcp.json
check rust=true docs/example/Cargo.toml
check rust=false _typos.toml .editorconfig
check rust=false .bazelrc bazel/crate.bzl docs/bazel.md
check rust=true .github/workflows/bazel.yml
check rust=false scripts/template/init.py scripts/template/update.sh
check rust=false dev/test.sh actions/app-broker/action.yml .claude-plugin/plugin.json
check rust=true ci/tools.txt
check rust=true docs/hosting.md
check rust=true README.md
check rust=true AGENTS.md
check rust=true crates/waaagh-core/README.md
check scripts=false crates/waaagh-core/src/lib.rs Cargo.lock
check rust=true Cargo.lock
check rust=true rust-toolchain.toml
check rust=true .cargo/config.toml
check rust=true .github/workflows/ci.yml
check rust=true scripts/ci/changes.sh
check rust=true docs/ci.md crates/waaagh-core/src/lib.rs
# The plugin's suites run for the plugin's files and for what they read outside them.
check scripts=true skills/orchestrate/scripts/gh-read.sh
check scripts=true skills/hive-cloud-agent/SKILL.md
check scripts=true dev/test.sh
check scripts=true hooks/hooks.json
check scripts=true models/README.md
check scripts=true README.md
check scripts=true docs/formal-verification.md
check scripts=true .claude/settings.json
check scripts=true .mcp.json
check scripts=true .claude-plugin/marketplace.json
check scripts=true .github/workflows/test.yml
check scripts=true testdata/lane-safety/ast-cases.tsv
check scripts=true scripts/ci/verdict.sh
# In doubt, everything runs: a file no rule covers, a change to the rules.
for c in rust scripts tla loom; do
  check "$c=true" new/thing.bin
  check "$c=true" docs/ci.md new/thing.bin
  check "$c=true" ci-verdict.toml
  # A list of no paths (scripts/prepush.sh with nothing changed) plans nothing.
  check "$c=false"
done
check tla=true docs/verification/JobLease.cfg
check tla=true scripts/verify.sh
check tla=false docs/ci.md crates/waaagh-jobs/src/mem.rs
check loom=true crates/waaagh-core/src/quota.rs
check loom=true Cargo.lock
check loom=false crates/waaagh-core/src/retry.rs docs/verification/JobLease.tla
check loom=true crates/waaagh-core/Cargo.toml
check kani= docs/ci.md

# What each event runs, in a throwaway repository whose only Kani crate is `proved`. The fake
# ci-verdict answers every check with $FAKE_ANSWER and says which commits it was asked about.
repo=$(mktemp -d)
trap 'rm -rf "$repo"' EXIT
mkdir -p "$repo/scripts/ci" "$repo/ci" "$repo/crates/proved/src" "$repo/apps/none/src" "$repo/.fake/bin"
cp "$here/changes.sh" "$here/verdict.sh" "$here/pinned-binary.sh" "$here/tools.sh" "$repo/scripts/ci/"
cat >"$repo/.fake/ci-verdict" <<'EOF'
#!/usr/bin/env bash
[[ -z "${FAKE_GARBLED:-}" ]] || { echo "rust=maybe"; exit 0; }
[[ -z "${FAKE_FAILS:-}" ]] || exit 2
how=$2
while (($#)); do [[ "$1" != --check ]] || echo "$2=${FAKE_ANSWER:-false}"; shift; done
echo "ci-verdict: $how" >&2
EOF
chmod +x "$repo/.fake/ci-verdict"
tar -czf "$repo/.fake/archive.tar.gz" -C "$repo/.fake" ci-verdict
cat >"$repo/.fake/bin/curl" <<'EOF'
#!/usr/bin/env bash
[[ -z "${FAKE_CURL_FAILS:-}" ]] || exit 22
while [[ $# -gt 0 ]]; do [[ "$1" != -o ]] || { cp "$ARCHIVE" "$2"; exit 0; }; shift; done
EOF
chmod +x "$repo/.fake/bin/curl"
echo "ci-verdict 1.2.3" >"$repo/ci/tools.txt"
sum() { if command -v sha256sum >/dev/null; then sha256sum "$@"; else shasum -a 256 "$@"; fi; }
hash=$(sum "$repo/.fake/archive.tar.gz")
for t in x86_64-unknown-linux-musl aarch64-unknown-linux-musl aarch64-apple-darwin; do
  echo "${hash%% *}  ci-verdict-$t-v1.2.3.tar.gz"
done >"$repo/ci/tools.sha256"
echo '#[cfg(kani)] mod proofs {}' >"$repo/crates/proved/src/lib.rs"
echo 'fn main() {}' >"$repo/apps/none/src/main.rs"
echo '.fake/' >"$repo/.gitignore"
commit() { git -C "$repo" add -A && git -C "$repo" -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false commit -qm "$1"; }
# Every run downloads again (a fresh PINNED_DIR), so a failing `curl` fails the plan.
event() {
  local want=$2 got
  got=$(PATH="$repo/.fake/bin:$PATH" ARCHIVE="$repo/.fake/archive.tar.gz" PINNED_DIR="$(mktemp -d "$repo/.fake/tools.XXXXXX")" \
    GITHUB_OUTPUT='' EVENT=$1 "$repo/scripts/ci/changes.sh" 2>/dev/null | paste -sd' ' -)
  if [[ "$got" != "$want" ]]; then
    echo "FAIL: $1 ($3) -> $got, want $want" >&2
    fail=1
  fi
}
git -C "$repo" init -q
commit first
event push "rust=false scripts=false tla=false loom=false kani=proved" "a repository's first commit"
echo '// edit' >>"$repo/crates/proved/src/lib.rs"
commit proved
event push "rust=false scripts=false tla=false loom=false kani=proved" "the last commit touched a Kani crate"
FAKE_ANSWER=true event pull_request "rust=true scripts=true tla=true loom=true kani=" "a PR never runs Kani"
echo '// edit' >>"$repo/apps/none/src/main.rs"
commit other
event push "rust=false scripts=false tla=false loom=false kani=" "the last commit touched no Kani crate"
event workflow_dispatch "rust=false scripts=false tla=false loom=false kani=proved" "a dispatch runs every harness"
# Fails safe: whatever goes wrong with the plan, every check runs.
FAKE_CURL_FAILS=1 event pull_request "rust=true scripts=true tla=true loom=true kani=" "the download failed"
FAKE_FAILS=1 event pull_request "rust=true scripts=true tla=true loom=true kani=" "ci-verdict failed"
FAKE_GARBLED=1 event pull_request "rust=true scripts=true tla=true loom=true kani=" "ci-verdict answered nonsense"
rm "$repo/ci/tools.sha256"
event pull_request "rust=true scripts=true tla=true loom=true kani=" "no pinned checksum"
# The answer goes to $GITHUB_OUTPUT once, kani included.
out="$repo/.fake/output"
PATH="$repo/.fake/bin:$PATH" GITHUB_OUTPUT=$out EVENT=pull_request "$repo/scripts/ci/changes.sh" >/dev/null 2>&1
if [[ "$(paste -sd' ' - <"$out")" != "rust=true scripts=true tla=true loom=true kani=" ]]; then
  echo "FAIL: GITHUB_OUTPUT has $(paste -sd' ' - <"$out")" >&2
  fail=1
fi
[[ $fail == 0 ]] && echo "changes.sh: ok"
exit $fail
