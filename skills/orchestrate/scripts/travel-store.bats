#!/usr/bin/env bats
# travel-store.sh (traveling-mode.md): MODE, LEASE and journal.tsv in the state store, one writer
# at a time through a lease and fast-forward-only pushes. Real git against a local bare "store".
# Run: bats travel-store.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  T=$BATS_TEST_TMPDIR
  git init -q --bare -b main "$T/store.git"
  git clone -q "$T/store.git" "$T/a" 2>/dev/null
  git -C "$T/a" commit -q --allow-empty -m init && git -C "$T/a" push -q origin HEAD:main
  git clone -q "$T/store.git" "$T/b" 2>/dev/null
  export ORCHESTRATE_NOW=1795200000   # 2026-11-21T...
}
ts() { local d=$1; shift; "$SCRIPTS/travel-store.sh" "$@" --store "$T/$d" --repo tinkworks/waaagh; }
lease_of() { git -C "$T/$1" show origin/main:kaeawc__waaagh/LEASE 2>/dev/null || true; }

@test "mode defaults to local; set-mode writes, journals and pushes it" {
  run ts a mode
  [ "$output" = local ]
  run "$SCRIPTS/travel-store.sh" set-mode traveling --store "$T/a" --repo tinkworks/waaagh
  [ "$status" -eq 0 ]
  run ts b mode
  [ "$output" = traveling ]
  [[ "$(cat "$T/b/kaeawc__waaagh/journal.tsv")" == *$'\thost\tmode\ttraveling' ]]
  run "$SCRIPTS/travel-store.sh" set-mode away --store "$T/a" --repo tinkworks/waaagh
  [ "$status" -eq 2 ]
}

@test "one writer: a take on a free lease pushes; another holder waits until it expires" {
  run ts a lease take --holder cloud-run:1
  [ "$status" -eq 0 ]
  [[ "$output" == "taken by cloud-run:1 until "* ]]
  [[ "$(lease_of a)" == "holder=cloud-run:1 expires=$((ORCHESTRATE_NOW + 5400)) since="* ]]
  run ts b lease take --holder cloud-run:2
  [ "$status" -eq 4 ]
  [[ "$output" == "held by cloud-run:1 until "* ]]
  # The same holder may take it again (a retried run), and renew it.
  run ts a lease take --holder cloud-run:1 --ttl 60
  [ "$status" -eq 0 ]
  ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 30)) run ts a lease renew --holder cloud-run:1
  [ "$status" -eq 0 ]
  run ts b lease renew --holder cloud-run:2
  [ "$status" -eq 4 ]
  # Expired: anyone may take it.
  ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 6000)) run ts b lease take --holder cloud-run:2
  [ "$status" -eq 0 ]
  [[ "$(cat "$T/b/kaeawc__waaagh/journal.tsv")" == *$'\tcloud-run:2\tlease-take\tfrom=cloud-run:1 expired=1'* ]]
}

# on_push DIR COMMAND: run COMMAND inside DIR's next push, after that command read the store and
# before its push lands: the race, made certain. With `always`, inside every push.
on_push() {
  local h="$T/$1/.git/hooks/pre-push"
  printf '#!/usr/bin/env bash\nunset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_PREFIX\necho x >>"%s/pushes"\n%s\n%s >/dev/null 2>&1\n' \
    "$T" "$([[ "${3:-}" == always ]] || echo 'rm -f "$0"')" "$2" >"$h"
  chmod +x "$h"
  git -C "$T/$1" config core.hooksPath "$T/$1/.git/hooks"   # test_helper turns hooks off
}
other() { echo "\"$SCRIPTS/travel-store.sh\" $1 --store \"$T/a\" --repo $2"; }
remote_file() { git -C "$T/store.git" show "main:$1"; }

@test "a push another repository's run beat is made again, and both land" {
  on_push b "$(other 'lease take --holder cloud-run:other' kaeawc/krit)"
  run ts b lease take --holder cloud-run:2
  [ "$status" -eq 0 ]
  [[ "$(remote_file kaeawc__waaagh/LEASE)" == "holder=cloud-run:2 "* ]]
  [[ "$(remote_file kaeawc__krit/LEASE)" == "holder=cloud-run:other "* ]]
  [ "$(remote_file kaeawc__waaagh/journal.tsv | wc -l)" -eq 1 ]   # journaled once, not once per try
}

@test "a lease another run took during the race is never overwritten" {
  on_push b "$(other 'lease take --holder cloud-run:1' tinkworks/waaagh)"
  run ts b lease take --holder cloud-run:2
  [ "$status" -eq 4 ]
  [[ "$output" == *"held by cloud-run:1 until "* ]]
  [[ "$(remote_file kaeawc__waaagh/LEASE)" == "holder=cloud-run:1 "* ]]
  [[ "$(remote_file kaeawc__waaagh/journal.tsv)" != *cloud-run:2* ]]
  [ "$(git -C "$T/b" rev-parse HEAD)" = "$(git -C "$T/store.git" rev-parse main)" ]
  # The same for a release: the lease expired and was taken while this run was pushing.
  export ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 6000))
  ts b lease take --holder cloud-run:2
  on_push b "ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 6000)) $(other 'lease take --holder cloud-run:3' tinkworks/waaagh)"
  run ts b lease release --holder cloud-run:2
  [ "$status" -eq 4 ]
  [[ "$(remote_file kaeawc__waaagh/LEASE)" == "holder=cloud-run:3 "* ]]
}

@test "unpushed journal rows survive another run's push, and the release pushes them" {
  ts b lease take --holder cloud-run:2
  ts b journal --actor cloud-run:2 --action label --detail "item=5"
  "$SCRIPTS/travel-store.sh" lease take --holder cloud-run:other --store "$T/a" --repo kaeawc/krit
  ts a journal --actor host --action note --detail same-file --push   # this repository's journal too
  echo state >"$T/b/kaeawc__waaagh/holds.tsv"                          # a state file not committed yet
  run ts b journal --actor cloud-run:2 --action pass --detail "merged=0"
  [ "$status" -eq 0 ]
  run ts b lease release --holder cloud-run:2
  [ "$status" -eq 0 ]
  [[ "$(remote_file kaeawc__waaagh/LEASE)" == "holder=none "* ]]
  [ "$(remote_file kaeawc__waaagh/holds.tsv)" = state ]
  [ "$(remote_file kaeawc__waaagh/journal.tsv | cut -f3 | sort | tr '\n' ' ')" = "label lease-release lease-take note pass " ]
  [[ "$(remote_file kaeawc__krit/LEASE)" == "holder=cloud-run:other "* ]]
}

@test "unpushed commits that really conflict are exit 3, and are kept" {
  ts b lease take --holder cloud-run:2
  git -C "$T/a" pull -q --ff-only
  echo mine >"$T/b/kaeawc__waaagh/x"; ts b journal --actor h --action n
  echo theirs >"$T/a/kaeawc__waaagh/x"; ts a push
  head=$(git -C "$T/b" rev-parse HEAD)
  run ts b lease release --holder cloud-run:2
  [ "$status" -eq 3 ]
  [[ "$output" == *"cannot fast-forward"*"conflict"* ]]
  [ "$(git -C "$T/b" rev-parse HEAD)" = "$head" ]
  [ ! -d "$T/b/.git/rebase-merge" ]
  [ "$(remote_file kaeawc__waaagh/x)" = theirs ]
}

@test "a push that always loses, or that the remote refuses, is exit 3 with nothing taken" {
  on_push b "$(other 'journal --actor o --action n --push' kaeawc/krit)" always
  ORCHESTRATE_STORE_TRIES=2 run ts b lease take --holder cloud-run:2
  [ "$status" -eq 3 ]
  [[ "$output" == *"push rejected 2 times"* ]]
  [ "$(wc -l <"$T/pushes")" -eq 2 ]
  [ ! -e "$T/b/kaeawc__waaagh/LEASE" ]
  # Refused by the remote: not a race, so one try, with git's own reason.
  rm "$T/pushes"; on_push b true always
  git -C "$T/store.git" config core.hooksPath "$T/store.git/hooks"
  printf '#!/bin/sh\necho "no writes today" >&2\nexit 1\n' >"$T/store.git/hooks/pre-receive"; chmod +x "$T/store.git/hooks/pre-receive"
  run ts b lease take --holder cloud-run:2
  [ "$status" -eq 3 ]
  [[ "$output" == *"push failed; nothing was changed"*"no writes today"* ]]
  [ "$(wc -l <"$T/pushes")" -eq 1 ]
  [ ! -e "$T/b/kaeawc__waaagh/LEASE" ]
  ORCHESTRATE_STORE_TRIES=0 run ts b mode
  [ "$status" -eq 2 ]
}

@test "runs that start together: every repository gets its lease, and one repository's goes to one run" {
  for i in 1 2 3 4 5; do git clone -q "$T/store.git" "$T/c$i" 2>/dev/null; done
  export ORCHESTRATE_STORE_TRIES=20
  for i in 1 2 3 4 5; do
    { rc=0; "$SCRIPTS/travel-store.sh" lease take --holder "run:$i" --store "$T/c$i" --repo "o/r$i" >/dev/null 2>&1 || rc=$?; echo "$rc" >"$T/rc$i"; } &
  done
  wait
  [ "$(cat "$T"/rc? | tr '\n' ' ')" = "0 0 0 0 0 " ]
  for i in 1 2 3 4 5; do [[ "$(remote_file "o__r$i/LEASE")" == "holder=run:$i "* ]]; done
  for i in 1 2 3 4 5; do
    { rc=0; "$SCRIPTS/travel-store.sh" lease take --holder "run:$i" --store "$T/c$i" --repo o/one >/dev/null 2>&1 || rc=$?; echo "$rc" >"$T/rc$i"; } &
  done
  wait
  [ "$(cat "$T"/rc? | sort | tr '\n' ' ')" = "0 4 4 4 4 " ]
  [ "$(remote_file o__one/journal.tsv | wc -l)" -eq 1 ]
}

@test "the .author cache is not an untracked file in the store" {
  ts a mode
  ts a mode
  echo x >"$T/a/.author"
  [ -z "$(git -C "$T/a" status --porcelain)" ]
  [ "$(grep -c author "$T/a/.git/info/exclude")" -eq 1 ]
  [ "$(grep -c journal "$T/a/.git/info/attributes")" -eq 1 ]
}

@test "a shallow checkout that only looks diverged is deepened and fast-forwarded" {
  # A cloud environment restores a cached shallow clone and fetches origin with a depth: the new
  # history no longer reaches the old HEAD, so a plain fast-forward fails although nothing diverged.
  git clone -q --depth 1 "file://$T/store.git" "$T/c" 2>/dev/null
  for i in 1 2 3 4; do git -C "$T/a" commit -q --allow-empty -m "n$i"; done
  git -C "$T/a" push -q origin HEAD:main
  git -C "$T/c" fetch -q --depth 1 origin main
  run git -C "$T/c" merge -q --ff-only origin/main
  [ "$status" -ne 0 ]
  run ts c lease take --holder cloud-run:1
  [ "$status" -eq 0 ]
  git -C "$T/a" fetch -q origin
  [[ "$(lease_of a)" == "holder=cloud-run:1 "* ]]
  [ "$(git -C "$T/c" rev-parse --is-shallow-repository)" = false ]
}

@test "release frees the lease only for its holder; journal appends rows and pushes on request" {
  run ts a lease take --holder host
  run ts b lease release --holder cloud-run:9
  [ "$status" -eq 4 ]
  run ts a lease release --holder host
  [ "$status" -eq 0 ]
  [[ "$(lease_of a)" == "holder=none expires=0 since="* ]]
  run ts a journal --actor cloud-run:1 --action merge-request --detail "pr=5 sha=abc" --push
  [ "$status" -eq 0 ]
  git -C "$T/b" pull -q --ff-only
  [[ "$(tail -1 "$T/b/kaeawc__waaagh/journal.tsv")" == *$'\tcloud-run:1\tmerge-request\tpr=5 sha=abc' ]]
  run ts a journal --actor x --action "two"$'\t'"cols"
  [ "$status" -eq 2 ]
  run ts a lease show
  [[ "$output" == "holder=none expires=0 since="* ]]
}

@test "scan finds anything resembling a credential, and passes a clean folder" {
  mkdir -p "$T/a/kaeawc__waaagh"
  printf 'decision: ship it\n' >"$T/a/kaeawc__waaagh/decisions.md"
  run ts a scan
  [ "$status" -eq 0 ]
  [ "$output" = clean ]
  printf 'token ghp_%s\n' "$(printf 'A%.0s' $(seq 1 36))" >>"$T/a/kaeawc__waaagh/decisions.md"
  printf -- '-----BEGIN RSA PRIVATE KEY-----\n' >"$T/a/kaeawc__waaagh/k.pem"
  run ts a scan
  [ "$status" -eq 3 ]
  [[ "$output" == *"decisions.md:2: looks like a credential"* ]]
  [[ "$output" == *"k.pem:1: looks like a credential"* ]]
}

@test "usage" {
  run "$SCRIPTS/travel-store.sh" lease take --store "$T/a" --repo tinkworks/waaagh
  [ "$status" -eq 2 ]
  run "$SCRIPTS/travel-store.sh" mode --store "$T/nope" --repo tinkworks/waaagh
  [ "$status" -eq 2 ]
  run "$SCRIPTS/travel-store.sh" mode --store "$T/a"
  [ "$status" -eq 2 ]
  run "$SCRIPTS/travel-store.sh" lease take --holder h --ttl 0 --store "$T/a" --repo tinkworks/waaagh
  [ "$status" -eq 2 ]
}
