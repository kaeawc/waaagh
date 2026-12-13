#!/usr/bin/env bats
# routines.sh (../routines.md): the RemoteTrigger bodies for the four traveling-mode routines, the
# record a teardown reads, and the labels. gh is stubbed. Run: bats routines.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  T=$BATS_TEST_TMPDIR FX="$T/fx"
  mkdir -p "$FX" "$T/bin"
  export FX PATH="$T/bin:$PATH" ORCHESTRATE_STATE_DIR="$T/state" ORCHESTRATE_NOW=1795200000
  cat >"$T/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "gh $*" >>"$FX/calls"
case "$*" in
  "api repos/o/r/labels?per_page=100&page=1 --jq .[].name")
    [ ! -f "$FX/labels-fail" ] || exit 1
    if [ -f "$FX/labels-two-pages" ]; then seq -f 'l%g' 100; else printf 'bug\ncloud-ready\ncloud-review\n'; fi ;;
  "api repos/o/r/labels?per_page=100&page=2 --jq .[].name") printf 'cloud-dispatch\n' ;;
  "api -X POST repos/o/r/labels "*) ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
STUB
  chmod +x "$T/bin/gh"
}
rt() { "$SCRIPTS/routines.sh" "$@"; }
ENV=env_0123abc

@test "render: the orchestrator gets its schedule, three sources and the cycle; created disabled" {
  run rt render --role orchestrator --repo o/r --env "$ENV"
  [ "$status" -eq 0 ]
  [ "$(jq -r .name <<<"$output")" = "travel: orchestrator (o/r)" ]
  [ "$(jq -r .enabled <<<"$output")" = false ]
  [ "$(jq -r .clear_mcp_connections <<<"$output")" = true ]
  [ "$(jq -r .cron_expression <<<"$output")" = "7 * * * *" ]
  [ "$(jq -r .job_config.ccr.environment_id <<<"$output")" = "$ENV" ]
  [ "$(jq -r .job_config.ccr.session_context.model <<<"$output")" = claude-haiku-5-5 ]
  [ "$(jq -r '[.job_config.ccr.session_context.sources[].git_repository.url] | join(" ")' <<<"$output")" = \
    "https://github.com/o/r https://github.com/o/orchestrate-state https://github.com/tinkworks/waaagh" ]
  p=$(jq -r '.job_config.ccr.events[0].data.message.content' <<<"$output")
  [[ "$p" == *'"$SCRIPTS/travel-cycle.sh" run --repo o/r --store "$STORE"'* ]]
  [[ "$p" != *"{{"* ]]
  [[ "$(jq -r '.job_config.ccr.events[0].data.uuid' <<<"$output")" =~ ^[0-9a-f-]{36}$ ]]
  run rt render --role orchestrator --repo o/r --env "$ENV" --minute 37 --store o/s --waaagh me/w --model claude-opus-5-5
  [ "$(jq -r .cron_expression <<<"$output")" = "37 * * * *" ]
  [ "$(jq -r .job_config.ccr.session_context.model <<<"$output")" = claude-opus-5-5 ]
  [[ "$(jq -c .job_config.ccr.session_context.sources <<<"$output")" == *'o/s"'*'me/w"'* ]]
}

@test "render: workers have no schedule, the sources and model their role needs; --update leaves name and enabled alone" {
  for r in implement repair; do
    run rt render --role "$r" --repo o/r --env "$ENV"
    [ "$(jq -r .name <<<"$output")" = "travel: worker-$r (o/r)" ]
    [ "$(jq -r 'has("cron_expression")' <<<"$output")" = false ]
    [ "$(jq -r .job_config.ccr.session_context.model <<<"$output")" = claude-opus-5-5 ]
    # waaagh too: a post-merge workflow runs on the branch through the App broker (#659).
    [ "$(jq -c '[.job_config.ccr.session_context.sources[].git_repository.url]' <<<"$output")" = '["https://github.com/o/r","https://github.com/tinkworks/waaagh"]' ]
    p=$(jq -r '.job_config.ccr.events[0].data.message.content' <<<"$output")
    [[ "$p" == *'"$SCRIPTS/app-broker.sh" dispatch --repo o/r --workflow <file> --ref '* && "$p" == *'app-broker.sh" result --repo o/r'* ]]
    [[ "$p" == *"SCRIPTS: run waaagh's scripts only from tinkworks/waaagh's main."* && "$p" != *"{{"* ]]
  done
  run rt render --role review --repo o/r --env "$ENV"
  [ "$(jq -r '.job_config.ccr.session_context.sources | length' <<<"$output")" -eq 2 ]
  [[ "$(jq -r '.job_config.ccr.events[0].data.message.content' <<<"$output")" == *'app-broker.sh" status --repo o/r'* ]]
  run rt render --role review --repo o/r --env "$ENV" --update
  [ "$(jq -r 'has("name") or has("enabled") or has("clear_mcp_connections")' <<<"$output")" = false ]
  [ "$(jq -r '.job_config.ccr.session_context.model' <<<"$output")" = claude-sonnet-5-5 ]
}

@test "hook: workers get github.com scope_id, a labeled event and a filter clause on their label; the orchestrator four events" {
  run rt hook --role implement --repo o/r --trigger-id trig_01A
  [ "$(jq -r '.scope_id' <<<"$output")" = github.com/o/r ]
  [ "$(jq -c '[.routine_trigger_id, .hook_type, .source]' <<<"$output")" = '["trig_01A","app","github"]' ]
  [ "$(jq -c '.events' <<<"$output")" = '["issues.labeled"]' ]
  [ "$(jq -c '.filter' <<<"$output")" = '{"clauses":[{"field":"issue.labels","op":"FILTER_OP_IN","values":["cloud-dispatch"]}]}' ]
  run rt hook --role review --repo o/r --trigger-id trig_01B
  [ "$(jq -r '.scope_id' <<<"$output")" = github.com/o/r ]
  [ "$(jq -c '.events' <<<"$output")" = '["pull_request.labeled"]' ]
  [ "$(jq -c '.filter' <<<"$output")" = '{"clauses":[{"field":"pr.labels","op":"FILTER_OP_IN","values":["cloud-review"]}]}' ]
  run rt hook --role repair --repo o/r --trigger-id trig_01C
  [ "$(jq -r '.scope_id' <<<"$output")" = github.com/o/r ]
  [ "$(jq -c '.events' <<<"$output")" = '["pull_request.labeled"]' ]
  [ "$(jq -c '.filter' <<<"$output")" = '{"clauses":[{"field":"pr.labels","op":"FILTER_OP_IN","values":["cloud-repair"]}]}' ]
  run rt hook --role triage --repo o/r --trigger-id trig_01F
  [ "$(jq -c '.events' <<<"$output")" = '["issues.labeled"]' ]
  [ "$(jq -c '.filter' <<<"$output")" = '{"clauses":[{"field":"issue.labels","op":"FILTER_OP_IN","values":["cloud-triage"]}]}' ]
  # The orchestrator: one compact body per line, every one scoped and wired to the same routine.
  run rt hook --role orchestrator --repo o/r --trigger-id trig_01D
  [ "$status" -eq 0 ]
  [ "$(wc -l <<<"$output" | tr -d ' ')" -eq 4 ]
  [ "$(jq -sc '[.[] | .routine_trigger_id + " " + .scope_id] | unique' <<<"$output")" = '["trig_01D github.com/o/r"]' ]
  [ "$(jq -sc '[.[] | .events[0]]' <<<"$output")" = '["pull_request.labeled","pull_request.closed","issues.labeled","pull_request_review.submitted"]' ]
  [ "$(jq -sc '[.[] | .filter.clauses[0].values[0] // null]' <<<"$output")" = '["cloud-tick","true","cloud-ready",null]' ]
  [ "$(jq -sc '.[1].filter.clauses[0] | [.field, .op]' <<<"$output")" = '["pr.merged","FILTER_OP_EQ"]' ]
}

@test "render: triage is a Sonnet worker with no schedule, on the repo and waaagh; re-runs go through the broker" {
  run rt render --role triage --repo o/r --env "$ENV"
  [ "$status" -eq 0 ]
  [ "$(jq -r .name <<<"$output")" = "travel: worker-triage (o/r)" ]
  [ "$(jq -r '.cron_expression // "none"' <<<"$output")" = none ]
  [ "$(jq -r .job_config.ccr.session_context.model <<<"$output")" = claude-sonnet-5-5 ]
  [ "$(jq -c '[.job_config.ccr.session_context.sources[].git_repository.url]' <<<"$output")" = '["https://github.com/o/r","https://github.com/tinkworks/waaagh"]' ]
  p=$(jq -r '.job_config.ccr.events[0].data.message.content' <<<"$output")
  [[ "$p" == *"cloud-triage"* && "$p" == *"repos/o/r/actions/runs/"* && "$p" != *"{{"* ]]
  # The session has no Actions write (#648): the App re-runs, and the prompt never POSTs a rerun.
  [[ "$p" == *'"$SCRIPTS/app-broker.sh" rerun --repo o/r --run <id>'* && "$p" == *"SCRIPTS: run waaagh's scripts only from tinkworks/waaagh's main."* ]]
  [[ "$p" != *"POST repos/o/r/actions/runs/"* ]]
  # waaagh's own triage routine lists it once.
  run rt render --role triage --repo tinkworks/waaagh --env "$ENV"
  [ "$(jq -c '[.job_config.ccr.session_context.sources[].git_repository.url]' <<<"$output")" = '["https://github.com/tinkworks/waaagh"]' ]
}

@test "ci-tick: names every pull_request workflow, none twice, never itself or the broker; no PR code runs" {
  d=$BATS_TEST_TMPDIR/co; mkdir -p "$d/.github/workflows"
  printf 'name: CI\non:\n  pull_request:\n  push:\n' >"$d/.github/workflows/ci.yml"
  printf "name: 'Lint'\non: [push, pull_request]\n" >"$d/.github/workflows/lint.yaml"
  printf 'name: Deploy\non:\n  push:\n' >"$d/.github/workflows/deploy.yml"
  printf 'name: app-broker\non:\n  pull_request:\n' >"$d/.github/workflows/app-broker.yml"
  printf 'name: ci-tick\non:\n  pull_request:\n' >"$d/.github/workflows/ci-tick.yml"
  printf 'on:\n  pull_request:\n' >"$d/.github/workflows/unnamed.yml"
  run rt ci-tick --dir "$d"
  [ "$status" -eq 0 ]
  [[ "$output" == *'workflows: [".github/workflows/unnamed.yml","CI","Lint"]'* ]]
  [[ "$output" != *"__WORKFLOWS__"* && "$output" != *"actions/checkout"* ]]
  [[ "$output" == *"permissions: {}"* ]]
  # Labelling a pull request needs pull-requests: write; issues: write alone is a 403 (every run in waaagh, spectra, krit).
  [[ "$output" == *"      pull-requests: write"* ]]
  rm "$d"/.github/workflows/{ci,lint,unnamed}.y*ml
  run rt ci-tick --dir "$d"
  [ "$status" -eq 2 ]
}

@test "hook #599: no bare owner/repo scope, no bare event name, no old labels filter, no draft event on repair" {
  run rt hook --role repair --repo o/r --trigger-id trig_01E
  [ "$(jq -r '.scope_id | startswith("github.com/")' <<<"$output")" = true ]
  [ "$(jq -r '.events | map(contains(".")) | all' <<<"$output")" = true ]
  [ "$(jq -r '.filter | has("labels")' <<<"$output")" = false ]
  [ "$(jq -r '.events | index("pull_request.labeled.draft")' <<<"$output")" = null ]
}

@test "record, list and forget keep the teardown's list" {
  run rt list --repo o/r
  [ "$output" = "none recorded" ]
  rt record --role orchestrator --repo o/r --trigger-id trig_01A
  rt record --role review --repo o/r --trigger-id trig_01B
  run rt record --role review --repo o/r --trigger-id trig_01B
  [ "$output" = "already recorded: trig_01B" ]
  run rt list --repo o/r
  [ "${#lines[@]}" -eq 2 ]
  [[ "${lines[0]}" == $'orchestrator\ttrig_01A\t2026-'* ]]
  run rt forget --repo o/r --trigger-id trig_01A
  [ "$output" = "forgot trig_01A" ]
  run rt forget --repo o/r --trigger-id trig_01A
  [ "$output" = "not recorded: trig_01A" ]
  run rt list --repo o/r
  [[ "$output" == review$'\t'trig_01B* ]]
}

@test "render: a source is listed once when the target repository is the waaagh checkout itself" {
  for role in orchestrator review; do
    run rt render --role "$role" --repo tinkworks/waaagh --env "$ENV"
    [ "$status" -eq 0 ]
    urls=$(jq -r '[.job_config.ccr.session_context.sources[].git_repository.url] | join(" ")' <<<"$output")
    [ "$(tr ' ' '\n' <<<"$urls" | sort | uniq -d)" = "" ]
    [[ "$urls" == "https://github.com/tinkworks/waaagh"* ]]
  done
  run rt render --role orchestrator --repo tinkworks/waaagh --env "$ENV"
  [ "$(jq '.job_config.ccr.session_context.sources | length' <<<"$output")" -eq 2 ]
}

@test "labels: dry run by default, --apply creates only the missing ones" {
  run rt labels --repo o/r
  [ "$status" -eq 0 ]
  [[ "$output" == *"have cloud-ready"*"would create cloud-dispatch"*"have cloud-review"* ]]
  [ -z "$(grep -- "-X POST" "$FX/calls" 2>/dev/null)" ]
  run rt labels --repo o/r --apply
  [ "$(grep -c -- '-X POST' "$FX/calls")" -eq 8 ]
  grep -q 'api -X POST repos/o/r/labels -f name=cloud-dispatched' "$FX/calls"
  grep -vq 'label list' "$FX/calls"
  touch "$FX/labels-two-pages"
  run rt labels --repo o/r
  [ "$status" -eq 0 ]
  [[ "$output" == *"have cloud-dispatch"*"would create cloud-dispatched"* ]]
  rm "$FX/labels-two-pages"
  touch "$FX/labels-fail"
  run rt labels --repo o/r
  [ "$status" -eq 3 ]
}

# The setup block of a rendered prompt: the line that makes the worktree.
setup_line() {
  rt render --role "$1" --repo tinkworks/waaagh --env "$ENV" |
    jq -r '.job_config.ccr.events[0].data.message.content' | grep '^D="\$(mktemp -d)/waaagh" && '
}

@test "render: every role sets SCRIPTS up the same way, once, before the first script runs" {
  want=$(setup_line orchestrator)
  for r in orchestrator implement repair review triage; do
    [ "$(setup_line "$r")" = "$want" ]
    p=$(rt render --role "$r" --repo o/r --env "$ENV" | jq -r '.job_config.ccr.events[0].data.message.content')
    [[ "${p%%'D="$(mktemp -d)'*}" != *'"$SCRIPTS/'* ]]
    [[ "$p" == *"never run these scripts from the checkout itself"* ]]
    [[ "$p" != *"checkout's skills/orchestrate/scripts"* ]]
  done
}

@test "render: the setup line runs main's scripts while a PR's branch is checked out, and fails closed" {
  export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
  git config --global user.name t; git config --global user.email t@example.invalid
  git config --global init.defaultBranch main
  up="$T/up" s=skills/orchestrate/scripts
  git init -q "$up"; mkdir -p "$up/$s"
  echo old >"$up/$s/x.sh"; git -C "$up" add .; git -C "$up" commit -qm old
  git clone -q "$up" "$T/co"
  git -C "$T/co" switch -qc work/pr; echo pr >"$T/co/$s/x.sh"; git -C "$T/co" commit -qam pr
  echo dirty >"$T/co/dirty"
  echo main >"$up/$s/x.sh"; git -C "$up" commit -qam main   # the checkout's origin/main is now stale
  git config --global "url.$up.insteadOf" https://github.com/tinkworks/waaagh
  line=$(setup_line orchestrator)
  run env W="$T/co" TMPDIR="$T" bash -c "$line"
  [ "$status" -eq 0 ]
  [[ "$output" == SCRIPTS=/*"/$s" ]]
  [ "$(cat "${output#SCRIPTS=}/x.sh")" = main ]
  [ "$(git -C "$T/co" branch --show-current)" = work/pr ]
  [ "$(cat "$T/co/$s/x.sh") $(cat "$T/co/dirty")" = "pr dirty" ]
  # A second run in a reused sandbox gets its own copy.
  run env W="$T/co" TMPDIR="$T" bash -c "$line"
  [ "$status" -eq 0 ]
  # No fetch, no SCRIPTS, even with an old FETCH_HEAD to fall back on.
  mv "$up" "$up.gone"
  run env W="$T/co" TMPDIR="$T" bash -c "$line"
  [ "$status" -ne 0 ]
  [[ "$output" != *SCRIPTS=* ]]
}

@test "usage" {
  run rt roles
  [ "$output" = $'orchestrator\nimplement\nrepair\nreview\ntriage' ]
  run rt render --role orchestrator --repo o/r
  [ "$status" -eq 2 ]
  run rt render --role nope --repo o/r --env "$ENV"
  [ "$status" -eq 2 ]
  run rt render --role orchestrator --repo o/r --env "$ENV" --minute 60
  [ "$status" -eq 2 ]
  run rt hook --role review --repo o/r --trigger-id bad
  [ "$status" -eq 2 ]
  run rt list --repo bad
  [ "$status" -eq 2 ]
  run rt
  [ "$status" -eq 2 ]
}
