#!/usr/bin/env bash
# lock-rules.sh against a fake `curl` and a fake binary: a failed download (when Cargo.lock changed) and a
# wrong SHA-256 fail, a change that leaves Cargo.lock alone skips, and --github follows GITHUB_ACTIONS.
# No network.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$tmp/repo/scripts/ci" "$tmp/repo/ci" "$tmp/bin"
cp "$here/lock-rules.sh" "$here/pinned-binary.sh" "$here/tools.sh" "$tmp/repo/scripts/ci/"
# Says what it was asked, and fails when FAKE_FAIL is set.
cat >"$tmp/lock-rules" <<'EOF'
#!/bin/sh
echo "ran $*"
[ -z "${FAKE_FAIL:-}" ]
EOF
chmod +x "$tmp/lock-rules"
tar -czf "$tmp/archive.tar.gz" -C "$tmp" lock-rules
cat >"$tmp/bin/curl" <<'EOF'
#!/usr/bin/env bash
[[ -z "${FAKE_CURL_FAILS:-}" ]] || exit 22
while [[ $# -gt 0 ]]; do [[ "$1" != -o ]] || { cp "$ARCHIVE" "$2"; exit 0; }; shift; done
EOF
chmod +x "$tmp/bin/curl"
export PATH="$tmp/bin:$PATH" ARCHIVE="$tmp/archive.tar.gz"
# CI runs this under Actions: only the --github case below sets it.
unset GITHUB_ACTIONS

sums() {
  for t in x86_64-unknown-linux-musl aarch64-unknown-linux-musl aarch64-apple-darwin; do
    echo "$1  lock-rules-$t-v1.2.3.tar.gz"
  done >ci/tools.sha256
}
cd "$tmp/repo"
echo "lock-rules 1.2.3" >ci/tools.txt
git init -q .
commit() { git -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -q --allow-empty -m "$1"; }
commit first
check() { scripts/ci/lock-rules.sh "$@" 2>&1; }

hash=$(if command -v sha256sum >/dev/null; then sha256sum "$tmp/archive.tar.gz"; else shasum -a 256 "$tmp/archive.tar.gz"; fi)
sums "${hash%% *}"
! out=$(FAKE_CURL_FAILS=1 check) || fail "a failed download must fail the job: $out"
grep -q '^::error title=lock-rules' <<<"$out" || fail "a failed download gave no error: $out"

out=$(check) || fail "the first commit: $out"
! grep -q -- '--base' <<<"$out" || fail "the first commit has nothing to compare with: $out"

# Without Cargo.lock in the change, the step skips before downloading anything.
commit second
out=$(FAKE_CURL_FAILS=1 check) || fail "a change without Cargo.lock must skip, even if the download fails: $out"
grep -q 'skipped' <<<"$out" || fail "the skip wasn't announced: $out"
! grep -q '^ran ' <<<"$out" || fail "a skipped step ran the binary: $out"
touch_lock() { echo "$1" >>Cargo.lock; git add Cargo.lock; }
touch_lock one
rm -rf target # the download is cached by hash
commit third
! out=$(FAKE_CURL_FAILS=1 check) || fail "a failed download with Cargo.lock changed must fail: $out"
grep -q '^::error title=lock-rules.*infrastructure' <<<"$out" || fail "the failure wasn't named infrastructure: $out"
out=$(check) || fail "the change passes: $out"
grep -qx 'ran --base HEAD^1 --warn duplicate --warn source' <<<"$out" || fail "the change wasn't checked: $out"
out=$(GITHUB_ACTIONS=true check) || fail "on GitHub: $out"
grep -qx 'ran --base HEAD^1 --warn duplicate --warn source --github' <<<"$out" || fail "--github wasn't passed on Actions: $out"
# A long commit message, and git failing, must not read as a first commit.
printf 'long\n\n%s\n' "$(printf 'x%.0s' {1..200000})" >"$tmp/message"
touch_lock two
git -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -q --allow-empty -F "$tmp/message"
out=$(check) || fail "a long commit message: $out"
grep -q -- '--base HEAD^1' <<<"$out" || fail "a long commit message skipped the check: $out"
! out=$(GIT_DIR=/nonexistent check) || fail "git failing must fail: $out"
out=$(check origin/main) || fail "an explicit base that doesn't resolve must still run the check: $out"
grep -q -- '--base origin/main' <<<"$out" || fail "the base was ignored: $out"
! out=$(FAKE_FAIL=1 check) || fail "a failed check must fail: $out"
git tag shallow-base HEAD^1
git update-ref -d refs/tags/shallow-base
git rev-parse HEAD >.git/shallow
out=$(check) || fail "a shallow checkout without the base: $out"
grep -q '^ran --base HEAD^1' <<<"$out" || fail "a missing base must run the check: $out"
rm .git/shallow

rm -rf target
sums "$(printf '0%.0s' {1..64})"
! out=$(check) || fail "a wrong SHA-256 must fail: $out"
! grep -q '^ran ' <<<"$out" || fail "an unverified binary was run: $out"

echo "lock-rules.test.sh: ok"
