#!/usr/bin/env bash
# verdict.sh against a fake `curl` and a fake ci-verdict: which commits each event plans from, and
# that a list of paths is planned whatever the event. No network. ci-verdict.toml's rules are tested
# by changes.test.sh and waaagh-classify, which reads the same file.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$tmp/repo/scripts/ci" "$tmp/repo/ci" "$tmp/bin"
cp "$here/verdict.sh" "$here/pinned-binary.sh" "$here/tools.sh" "$tmp/repo/scripts/ci/"
# Says what it was asked.
cat >"$tmp/ci-verdict" <<'EOF'
#!/usr/bin/env bash
echo "ran $*"
EOF
chmod +x "$tmp/ci-verdict"
tar -czf "$tmp/archive.tar.gz" -C "$tmp" ci-verdict
cat >"$tmp/bin/curl" <<'EOF'
#!/usr/bin/env bash
while [[ $# -gt 0 ]]; do [[ "$1" != -o ]] || { cp "$ARCHIVE" "$2"; exit 0; }; shift; done
EOF
chmod +x "$tmp/bin/curl"
export PATH="$tmp/bin:$PATH" ARCHIVE="$tmp/archive.tar.gz" PINNED_DIR="$tmp/tools"

cd "$tmp/repo"
echo "ci-verdict 1.2.3" >ci/tools.txt
hash=$(if command -v sha256sum >/dev/null; then sha256sum "$tmp/archive.tar.gz"; else shasum -a 256 "$tmp/archive.tar.gz"; fi)
for t in x86_64-unknown-linux-musl aarch64-unknown-linux-musl aarch64-apple-darwin; do
  echo "${hash%% *}  ci-verdict-$t-v1.2.3.tar.gz"
done >ci/tools.sha256

out=$(EVENT=pull_request scripts/ci/verdict.sh plan --check rust --check scripts) || fail "plan: $out"
[[ "$out" == "ran plan --base HEAD^1 --check rust --check scripts" ]] || fail "a pull request plans from its merge commit: $out"
for event in push workflow_dispatch ""; do
  out=$(EVENT=$event scripts/ci/verdict.sh plan --check tla) || fail "plan: $out"
  [[ "$out" == "ran plan --all --check tla" ]] || fail "${event:-no event} runs everything: $out"
done
out=$(EVENT=push scripts/ci/verdict.sh plan --paths - --check rust) || fail "plan: $out"
[[ "$out" == "ran plan --paths - --check rust" ]] || fail "a list of paths is planned as it is: $out"
! out=$(scripts/ci/verdict.sh 2>&1) || fail "no command must fail: $out"
! out=$(scripts/ci/verdict.sh result 2>&1) || fail "an unknown command must fail: $out"

echo "verdict.test.sh: ok"
