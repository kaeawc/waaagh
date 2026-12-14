#!/usr/bin/env bats
# orch_git_net (_lib.sh, #442): git network operations never block on a prompt or an approval.

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  T=$BATS_TEST_TMPDIR
  mkdir -p "$T/bin" "$T/state/o__r" "$T/tmp"
  # A stub ssh: records its arguments; with -o BatchMode=yes it refuses like a key-less host, else
  # it waits for input (a prompt) and would hang a real run.
  cat >"$T/bin/ssh" <<STUB
#!/usr/bin/env bash
echo "\$*" >>"$T/ssh-calls"
case "\$*" in
  *BatchMode=yes*) echo "git@example.test: Permission denied (publickey)." >&2; exit 255 ;;
esac
read -r -t 30 _ || true
exit 255
STUB
  chmod +x "$T/bin/ssh"
  export PATH="$T/bin:$PATH" TMPDIR="$T/tmp"
  export ORCHESTRATE_STATE_DIR="$T/state"
  unset GIT_SSH_COMMAND GIT_SSH ORCHESTRATE_REPO ORCHESTRATE_GIT_NET_TIMEOUT
  CO="$T/checkout"
  git init -q "$CO"
  git -C "$CO" remote add origin git@github.com:o/r.git
}

net() { bash -c 'source "$1/_lib.sh"; shift; orch_git_net "$@"' _ "$SCRIPTS" "$@" </dev/null; }

# An ssh that records its arguments and refuses at once, BatchMode or not.
plain_ssh() {
  printf '#!/usr/bin/env bash\necho "$*" >>"%s/ssh-calls"\necho "Permission denied (publickey)." >&2\nexit 255\n' "$T" >"$T/bin/ssh"
}

# An ssh that ignores BatchMode and hangs, like an ssh agent waiting for an approval. It writes a
# line to stderr first, records its PID, then waits for $T/release (at most 30 s).
hanging_ssh() {
  cat >"$T/bin/ssh" <<STUB
#!/usr/bin/env bash
echo "agent: waiting for approval" >&2
echo \$\$ >"$T/ssh-pid"
for _ in \$(seq 300); do [ -e "$T/release" ] && break; sleep 0.1; done
echo "agent: denied" >&2
exit 255
STUB
}

@test "a prompting ssh is refused at once with a prompt-refused reason after git's stderr" {
  start=$SECONDS
  run net -C "$CO" ls-remote origin
  [ "$status" -ne 0 ]
  [ $((SECONDS - start)) -lt 10 ]
  [[ "${lines[${#lines[@]}-1]}" == "orch_git_net: prompt-refused: "*"Permission denied (publickey)"* ]]
  grep -q 'BatchMode=yes' "$T/ssh-calls"
}

@test "git's exit status is kept and no temp file is left" {
  run net -C "$CO" ls-remote origin
  [ "$status" -eq 128 ]
  [ -z "$(ls -A "$T/tmp")" ]
}

@test "a failure that is not a refusal prints no prompt-refused line" {
  run net -C "$CO" ls-remote "$T/missing.git"
  [ "$status" -ne 0 ]
  [[ "$output" != *prompt-refused* ]]
}

@test "a caller-set GIT_SSH_COMMAND is passed to git unchanged" {
  plain_ssh
  GIT_SSH_COMMAND="ssh -i /nonexistent-key" run net -C "$CO" ls-remote origin
  [ "$(cat "$T/ssh-calls")" != "" ]
  grep -q -- '-i /nonexistent-key' "$T/ssh-calls"
  [ "$(grep -c 'BatchMode' "$T/ssh-calls" || true)" = 0 ]
}

@test "a caller-set GIT_SSH is used and no GIT_SSH_COMMAND is added" {
  printf '#!/usr/bin/env bash\necho "custom ${GIT_SSH_COMMAND:-unset} $*" >>"%s/custom-calls"\nexit 255\n' "$T" >"$T/custom-ssh"
  chmod +x "$T/custom-ssh"
  GIT_SSH="$T/custom-ssh" run net -C "$CO" ls-remote origin
  [ "$status" -ne 0 ]
  grep -q '^custom unset ' "$T/custom-calls"
  [ "$(grep -c 'BatchMode' "$T/custom-calls" || true)" = 0 ]
  [ ! -e "$T/ssh-calls" ]
}

@test "core.sshCommand is the base when GIT_SSH_COMMAND is unset" {
  git -C "$CO" config core.sshCommand "ssh -v"
  run net -C "$CO" ls-remote origin
  [[ "$output" == *prompt-refused* ]]
  grep -q -- '-v -o BatchMode=yes' "$T/ssh-calls"
}

@test "a successful ls-remote passes stdout through unchanged, with or without a time limit" {
  git init -q "$T/up"
  git -C "$T/up" commit -q --allow-empty -m one
  sha=$(git -C "$T/up" rev-parse HEAD)
  run net -C "$CO" ls-remote "file://$T/up" HEAD
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf '%s\tHEAD' "$sha")" ]
  ORCHESTRATE_GIT_NET_TIMEOUT=0 run net -C "$CO" ls-remote "file://$T/up" HEAD
  [ "$output" = "$(printf '%s\tHEAD' "$sha")" ]
  ORCHESTRATE_GIT_NET_TIMEOUT=soon run net -C "$CO" ls-remote "file://$T/up" HEAD
  [ "$output" = "$(printf '%s\tHEAD' "$sha")" ]
}

@test "an ssh that hangs despite BatchMode is cut off by the time limit, leaving no process or file" {
  hanging_ssh
  start=$SECONDS
  ORCHESTRATE_GIT_NET_TIMEOUT=2 run net -C "$CO" ls-remote origin
  [ "$status" -eq 124 ]
  [ $((SECONDS - start)) -lt 8 ]
  [[ "$output" == *"agent: waiting for approval"* ]]
  [ "${lines[${#lines[@]}-1]}" = "orch_git_net: timed-out after 2s: an ssh agent or credential helper may be waiting for an approval (see failure-triage.md)" ]
  pid=$(cat "$T/ssh-pid")
  run kill -0 "$pid"
  [ "$status" -ne 0 ]
  [ -z "$(ls -A "$T/tmp")" ]
}

@test "git's stderr streams while git still runs" {
  hanging_ssh
  bash -c 'source "$1/_lib.sh"; shift; orch_git_net "$@"' _ "$SCRIPTS" -C "$CO" ls-remote origin </dev/null >/dev/null 2>"$T/cap" &
  bg=$!
  for _ in $(seq 100); do grep -q 'waiting for approval' "$T/cap" && break; sleep 0.1; done
  grep -q 'waiting for approval' "$T/cap"
  kill -0 "$bg"
  touch "$T/release"
  wait "$bg" || true
  grep -q 'agent: denied' "$T/cap"
}

@test "git-net.env is read as data: only url insteadOf pairs reach git, others are warned and ignored" {
  cat >"$T/state/o__r/git-net.env" <<ENV
# an HTTPS override, and keys that would run a command
  export GIT_SSH_COMMAND="ssh -o Marker=fromenv"
GIT_CONFIG_COUNT='3'
GIT_CONFIG_KEY_0=core.sshCommand
GIT_CONFIG_VALUE_0=touch $T/executed
GIT_CONFIG_KEY_1=url.https://example.test/.insteadOf
GIT_CONFIG_VALUE_1=\$(touch $T/executed)
GIT_CONFIG_KEY_2=url.https://example.test/.pushInsteadOf

GIT_DIR=/nonexistent
false
X="\${UNSET_VAR}"
ENV
  plain_ssh
  printf 'LEAK=1' >>"$T/state/o__r/git-net.env"
  run /bin/bash -c 'set -euo pipefail; source "$1/_lib.sh"; rc=0
    orch_git_net -C "$2" ls-remote origin </dev/null 2>"$3/err" || rc=$?
    echo "rc=$rc leak=${LEAK:-none} ssh=${GIT_SSH_COMMAND:-none} count=${GIT_CONFIG_COUNT:-none}"' _ "$SCRIPTS" "$CO" "$T"
  [ "$output" = "rc=128 leak=none ssh=none count=none" ]
  # The file's GIT_SSH_COMMAND and core.sshCommand are ignored: plain ssh with BatchMode ran.
  [ "$(grep -c 'Marker=fromenv' "$T/ssh-calls" || true)" = 0 ]
  grep -q 'BatchMode=yes' "$T/ssh-calls"
  [ ! -e "$T/executed" ]
  [ "$(grep -c 'git-net.env line .* ignored' "$T/err")" = 5 ]
  grep -q 'line 2 ignored' "$T/err"
  grep -q 'key core.sshCommand ignored' "$T/err"
  grep -q 'key url.https://example.test/.pushInsteadOf ignored' "$T/err"
  # The kept pair reaches git as given, with no expansion, numbered after the caller's own.
  run net -C "$CO" config --get url.https://example.test/.insteadof
  [ "${lines[${#lines[@]}-1]}" = "\$(touch $T/executed)" ]
  GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=orch.mine GIT_CONFIG_VALUE_0=kept run net -C "$CO" config --get orch.mine
  [ "${lines[${#lines[@]}-1]}" = kept ]
  [ ! -e "$T/executed" ]
}

@test "ORCHESTRATE_REPO picks the state dir when the checkout has no GitHub origin" {
  git -C "$CO" remote set-url origin "ssh://git@example.test/x/y.git"
  printf 'GIT_CONFIG_KEY_0=url.https://viarepo.test/.insteadOf\nGIT_CONFIG_VALUE_0=ssh://git@example.test/\n' >"$T/state/o__r/git-net.env"
  ORCHESTRATE_REPO=o/r run net -C "$CO" config --get url.https://viarepo.test/.insteadof
  [ "${lines[${#lines[@]}-1]}" = "ssh://git@example.test/" ]
}

@test "origin URL forms with a port, credentials or a trailing slash give the repo" {
  for url in ssh://git@github.com:22/o/r.git https://x-access-token:T@github.com/o/r.git https://github.com/o/r/ git@github.com:o/r org-4@github.com:o/r.git; do
    run bash -c 'source "$1/_lib.sh"; _orch_url_slug_into s "$2"; echo "$s"' _ "$SCRIPTS" "$url"
    [ "$output" = o/r ] || { echo "$url -> $output"; false; }
  done
  run bash -c 'source "$1/_lib.sh"; _orch_url_slug_into s "$2"; echo "[$s]"' _ "$SCRIPTS" https://example.test/o/r
  [ "$output" = "[]" ]
  # A GitHub Enterprise host named by GH_HOST reads offline too; its dots match only dots.
  for url in git@ghe.example.test:o/r.git https://ghe.example.test/o/r; do
    GH_HOST=ghe.example.test run bash -c 'source "$1/_lib.sh"; _orch_url_slug_into s "$2"; echo "$s"' _ "$SCRIPTS" "$url"
    [ "$output" = o/r ] || { echo "$url -> $output"; false; }
  done
  GH_HOST=ghe.example.test run bash -c 'source "$1/_lib.sh"; _orch_url_slug_into s "$2"; echo "[$s]"' _ "$SCRIPTS" https://gheXexample.test/o/r
  [ "$output" = "[]" ]
}

@test "a push that runs a pre-push hook gets the longer hook limit unless a limit is set" {
  git init -q --bare "$T/up.git"
  git -C "$CO" commit -q --allow-empty -m one
  mkdir -p "$CO/.hooks"
  printf '#!/bin/sh\nexit 0\n' >"$CO/.hooks/pre-push"
  chmod +x "$CO/.hooks/pre-push"
  git -C "$CO" config core.hooksPath .hooks
  pushit() {
    bash -c 'source "$1/_lib.sh"; shift; orch_timeout() { echo "limited $1" >>"$T/limited"; shift; "$@"; }
      T=$1; shift; orch_git_net "$@"' _ "$SCRIPTS" "$T" "$@" </dev/null
  }
  run pushit -C "$CO" push -q "$T/up.git" HEAD:refs/heads/a
  [ "$status" -eq 0 ]
  [ "$(sed -n 1p "$T/limited")" = "limited 1800" ]
  ORCHESTRATE_GIT_NET_HOOK_TIMEOUT=600 run pushit -C "$CO" push -q "$T/up.git" HEAD:refs/heads/b
  [ "$(sed -n 2p "$T/limited")" = "limited 600" ]
  run pushit -C "$CO" push -q --no-verify "$T/up.git" HEAD:refs/heads/c
  [ "$(sed -n 3p "$T/limited")" = "limited 90" ]
  ORCHESTRATE_GIT_NET_TIMEOUT=30 run pushit -C "$CO" push -q "$T/up.git" HEAD:refs/heads/d
  [ "$(sed -n 4p "$T/limited")" = "limited 30" ]
  [ "$(git -C "$T/up.git" for-each-ref --format='%(refname:short)' | tr '\n' ' ')" = "a b c d " ]
}

@test "a missing git-net.env changes nothing" {
  run net ls-remote "file://$CO"
  [ "$status" -eq 0 ]
}
