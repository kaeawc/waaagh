#!/usr/bin/env bats
# The waaagh-bot App broker (#268): app-broker.sh dispatches the app-broker.yml workflow (which
# alone holds the App's key) and reads its result; travel-guard.sh switches the ruleset that makes
# GitHub require the App's orchestrate/review status while traveling. gh is stubbed.
# Run: bats app-broker.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  ROOT="$(cd "$SCRIPTS/../../.." && pwd)"
  FX="$BATS_TEST_TMPDIR/fx"; mkdir -p "$FX" "$BATS_TEST_TMPDIR/bin"
  export FX PATH="$BATS_TEST_TMPDIR/bin:$PATH" GH_READ_JITTER=0 GH_READ_FAKE_SLEEP=1
  unset WAAAGH_APP_ID
  cat >"$BATS_TEST_TMPDIR/bin/gh" <<'STUB'
#!/usr/bin/env bash
gh_args=("$@")
printf '%s\n' "$*" >>"$FX/calls"
# The body a call sends on stdin (--input -), if any.
for a in "$@"; do [ "$a" != "--input" ] || cat >>"$FX/bodies"; done
case "$*" in
  "api repos/o/r") echo '{"default_branch":"main"}' ;;
  "api -X POST repos/o/r/dispatches --input -")
    [ ! -f "$FX/dispatch-fails" ] || { echo "HTTP 403: Resource not accessible by integration" >&2; exit 1; } ;;
  "api --paginate repos/o/r/commits/"*"/statuses"*) cat "$FX/statuses.json" ;;
  "api repos/o/r/actions/workflows/post-merge.yml/runs?branch=work/7-auto&event=workflow_dispatch&per_page=1"*)
    [ ! -f "$FX/runs-fail" ] || { echo "HTTP 502" >&2; exit 1; }
    cat "$FX/runs.json" ;;
  "api repos/o/r/rulesets?"*) [ ! -f "$FX/rulesets-fail" ] || { echo "HTTP 404" >&2; exit 1; }; cat "$FX/rulesets.json" 2>/dev/null || echo '[]' ;;
  "api repos/o/r/rulesets/"*) cat "$FX/ruleset.json" ;;
  "api -X POST repos/o/r/rulesets --input -") echo '{"id": 77}' ;;
  "api -X PUT repos/o/r/rulesets/"*) echo '{}' ;;
  "api repos/tinkworks/waaagh/git/matching-refs/tags/v --jq .[].ref"*)
    [ ! -f "$FX/tags-fail" ] || { echo "HTTP 502" >&2; exit 1; }
    cat "$FX/tags" 2>/dev/null || true ;;
  "api repos/tinkworks/waaagh/commits/main --jq .sha"*) echo fedcba9876543210fedcba9876543210fedcba98 ;;
  "api repos/tinkworks/waaagh/commits/v0.10.0 --jq .sha"*) echo 1111111111111111111111111111111111111111 ;;
  "api repos/tinkworks/waaagh/commits/nope --jq .sha"*) echo "HTTP 404: No commit found" >&2; exit 1 ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/gh"
  SHA=0123456789abcdef0123456789abcdef01234567
}
ab() { "$SCRIPTS/app-broker.sh" "$@" --repo o/r; }
tg() { "$SCRIPTS/travel-guard.sh" "$@" --repo o/r; }

@test "status and merge send a repository_dispatch with the request as its payload" {
  run ab status --pr 5 --sha "$SHA" --description "ship at head"
  [ "$status" -eq 0 ]
  [[ "$output" == "dispatched status pr=5 sha=0123456789ab repo=o/r: confirm with app-broker.sh check --sha $SHA"* ]]
  grep -qxF "api -X POST repos/o/r/dispatches --input -" "$FX/calls"
  [ "$(jq -sc 'last' "$FX/bodies")" = "$(jq -cn --arg s "$SHA" '{event_type: "app-broker", client_payload: {op: "status", pr: "5", sha: $s, state: "success", description: "ship at head"}}')" ]
  run ab merge --pr 5 --sha "$SHA" --method merge
  [ "$status" -eq 0 ]
  [ "$(jq -sc 'last' "$FX/bodies")" = "$(jq -cn --arg s "$SHA" '{event_type: "app-broker", client_payload: {op: "merge", pr: "5", sha: $s, method: "merge"}}')" ]
  # No workflow_dispatch: a cloud session lacks the Actions write it needs (#268).
  [ "$(grep -c 'actions/workflows' "$FX/calls" || true)" -eq 0 ]
  touch "$FX/dispatch-fails"
  run ab status --pr 5 --sha "$SHA"
  [ "$status" -eq 3 ]
  [[ "$output" == "app-broker.sh: dispatch refused: HTTP 403"* ]]
}

@test "rerun sends op=rerun with the run ID, failed jobs unless --full (#648)" {
  run ab rerun --run 4242
  [ "$status" -eq 0 ]
  [[ "$output" == "dispatched rerun run=4242 full=false repo=o/r: confirm on the next pass that run 4242's run_attempt is 2"* ]]
  [ "$(jq -sc 'last' "$FX/bodies")" = '{"event_type":"app-broker","client_payload":{"op":"rerun","run":"4242","full":"false"}}' ]
  run ab rerun --run 4242 --full
  [ "$status" -eq 0 ]
  [ "$(jq -sc 'last.client_payload.full' "$FX/bodies")" = '"true"' ]
  # Never the Actions API itself: the caller has no Actions write.
  [ "$(grep -c 'actions/runs' "$FX/calls" || true)" -eq 0 ]
  touch "$FX/dispatch-fails"
  run ab rerun --run 4242
  [ "$status" -eq 3 ]
  [[ "$output" == "app-broker.sh: dispatch refused: HTTP 403"* ]]
}

@test "dispatch asks the App to start a workflow on main or a work/* branch only (#659)" {
  run ab dispatch --workflow post-merge.yml --ref work/7-auto
  [ "$status" -eq 0 ]
  [[ "$output" == "dispatched dispatch workflow=post-merge.yml ref=work/7-auto repo=o/r: read the run on the next pass with app-broker.sh result --repo o/r --workflow post-merge.yml --ref work/7-auto"* ]]
  [ "$(jq -sc 'last' "$FX/bodies")" = '{"event_type":"app-broker","client_payload":{"op":"dispatch","workflow":"post-merge.yml","ref":"work/7-auto"}}' ]
  run ab dispatch --workflow release.yaml --ref main
  [ "$status" -eq 0 ]
  [ "$(jq -sc 'last.client_payload | [.workflow, .ref]' "$FX/bodies")" = '["release.yaml","main"]' ]
  # Never the Actions API itself: the caller has no Actions write.
  [ "$(grep -c 'actions/workflows' "$FX/calls" || true)" -eq 0 ]
  n=$(wc -l <"$FX/calls")
  # The allowlist: no other branch, no tag or SHA, no path, never the broker itself.
  for bad in "--ref feature/x" "--ref develop" "--ref work/" "--ref work/../main" "--ref refs/heads/main" \
    "--ref $SHA" "--ref work/7;rm" "--ref" "--workflow"; do
    case "$bad" in --ref*) args=(--workflow post-merge.yml $bad) ;; *) args=(--ref main $bad) ;; esac
    run ab dispatch "${args[@]}"
    [ "$status" -eq 2 ] || { echo "accepted: $bad"; false; }
  done
  for bad in ../ci.yml .github/workflows/ci.yml ci ci.yml.bak app-broker.yml app-broker.yaml '$(id).yml'; do
    run ab dispatch --workflow "$bad" --ref main
    [ "$status" -eq 2 ] || { echo "accepted: $bad"; false; }
  done
  [ "$(wc -l <"$FX/calls")" -eq "$n" ]
  touch "$FX/dispatch-fails"
  run ab dispatch --workflow post-merge.yml --ref work/7-auto
  [ "$status" -eq 3 ]
  [[ "$output" == "app-broker.sh: dispatch refused: HTTP 403"* ]]
}

@test "result reads the newest workflow_dispatch run of the workflow on the branch (#659)" {
  echo '{"total_count": 0, "workflow_runs": []}' >"$FX/runs.json"
  run ab result --workflow post-merge.yml --ref work/7-auto
  [ "$status" -eq 4 ]
  [ "$output" = absent ]
  jq -n --arg s "$SHA" '{workflow_runs: [{id: 99, status: "completed", conclusion: "success", head_sha: $s,
    created_at: "2026-12-11T08:00:00Z", html_url: "https://github.com/o/r/actions/runs/99"}]}' >"$FX/runs.json"
  run ab result --workflow post-merge.yml --ref work/7-auto
  [ "$status" -eq 0 ]
  [ "$output" = "completed success run=99 head=$SHA at 2026-12-11T08:00:00Z https://github.com/o/r/actions/runs/99" ]
  jq '.workflow_runs[0] |= (.status = "in_progress" | .conclusion = null)' "$FX/runs.json" >"$FX/r2" && mv "$FX/r2" "$FX/runs.json"
  run ab result --workflow post-merge.yml --ref work/7-auto
  [[ "$output" == "in_progress - run=99 "* ]]
  touch "$FX/runs-fail"
  run ab result --workflow post-merge.yml --ref work/7-auto
  [ "$status" -eq 3 ]
  # Reads only: never a dispatch.
  [ "$(grep -c dispatches "$FX/calls" || true)" -eq 0 ]
}

@test "check reads the newest orchestrate/review on the head, and its poster" {
  jq -n '[[{context: "ci", state: "success", creator: {login: "x"}, updated_at: "2026-11-20T01:00:00Z"},
           {context: "orchestrate/review", state: "pending", creator: {login: "waaagh-bot[bot]"}, updated_at: "2026-11-20T01:00:00Z"},
           {context: "orchestrate/review", state: "success", creator: {login: "waaagh-bot[bot]"}, updated_at: "2026-11-20T02:00:00Z"}]]' \
    | jq -c '.[]' >"$FX/statuses.json"
  run ab check --sha "$SHA"
  [ "$status" -eq 0 ]
  [ "$output" = "success by waaagh-bot[bot] at 2026-11-20T02:00:00Z" ]
  echo '[{"context": "ci", "state": "success"}]' >"$FX/statuses.json"
  run ab check --sha "$SHA"
  [ "$status" -eq 4 ]
  [ "$output" = absent ]
}

@test "bad requests are refused before any GitHub call" {
  run ab status --pr 5 --sha abc123
  [ "$status" -eq 2 ]
  run ab merge --pr x --sha "$SHA"
  [ "$status" -eq 2 ]
  run ab status --pr 5 --sha "$SHA" --state shipped
  [ "$status" -eq 2 ]
  run ab merge --pr 5 --sha "$SHA" --method fast-forward
  [ "$status" -eq 2 ]
  run ab status --pr 5 --sha "$SHA" --description "$(printf 'x%.0s' $(seq 1 141))"
  [ "$status" -eq 2 ]
  run "$SCRIPTS/app-broker.sh" approve
  [ "$status" -eq 2 ]
  run ab rerun
  [ "$status" -eq 2 ]
  run ab rerun --run 12abc
  [ "$status" -eq 2 ]
  run ab rerun --run 0
  [ "$status" -eq 2 ]
  [ ! -e "$FX/calls" ]
}

@test "travel-guard creates the ruleset requiring the App's status, then switches it off and on" {
  run tg status
  [ "$output" = absent ]
  run tg on
  [ "$status" -eq 2 ]
  [[ "$output" == *"needs --app-id"* ]]
  WAAAGH_APP_ID=5846220 run tg on
  [ "$status" -eq 0 ]
  [ "$output" = "on id=77 (created)" ]
  jq -e '.name == "waaagh travel guard" and .enforcement == "active" and .conditions.ref_name.include == ["~DEFAULT_BRANCH"]
    and .rules[0].parameters.required_status_checks == [{context: "orchestrate/review", integration_id: 5846220}]' "$FX/bodies"
  echo '[{"id": 77, "name": "waaagh travel guard"}, {"id": 9, "name": "other"}]' >"$FX/rulesets.json"
  run tg off
  [ "$status" -eq 0 ]
  [ "$output" = "off id=77" ]
  grep -qx 'api -X PUT repos/o/r/rulesets/77 --input -' "$FX/calls"
  [ "$(jq -rs 'last | .enforcement' "$FX/bodies")" = disabled ]
  echo '{"id": 77, "enforcement": "disabled"}' >"$FX/ruleset.json"
  run tg status
  [ "$output" = "off id=77" ]
  run tg on --app-id 5846220
  [ "$output" = "on id=77" ]
  [ "$(jq -rs 'last | .enforcement' "$FX/bodies")" = active ]
  rm "$FX/rulesets.json"; run tg off
  [ "$output" = "absent (nothing to turn off)" ]
  touch "$FX/rulesets-fail"; run tg status
  [ "$status" -eq 3 ]
}

@test "workflow pins the broker action; waaagh's own copy differs only in running it locally" {
  # Before the first release tag: main.
  run "$SCRIPTS/app-broker.sh" workflow
  [ "$status" -eq 0 ]
  [[ "$output" == *"uses: tinkworks/waaagh/actions/app-broker@fedcba9876543210fedcba9876543210fedcba98 # main"* ]]
  [[ "$output" != *__WAAAGH_* ]]
  # The newest vX.Y.Z tag by version order, so Dependabot can bump the pin (#359).
  printf 'refs/tags/v0.9.0\nrefs/tags/v0.10.0\nrefs/tags/v0.10.0-rc1\nrefs/tags/vnext\n' >"$FX/tags"
  run "$SCRIPTS/app-broker.sh" workflow
  [ "$status" -eq 0 ]
  [[ "$output" == *"uses: tinkworks/waaagh/actions/app-broker@1111111111111111111111111111111111111111 # v0.10.0"* ]]
  run "$SCRIPTS/app-broker.sh" workflow --ref main
  [[ "$output" == *"@fedcba9876543210fedcba9876543210fedcba98 # main"* ]]
  touch "$FX/tags-fail"; run "$SCRIPTS/app-broker.sh" workflow
  [ "$status" -eq 3 ]
  [[ "$output" == *"cannot list the release tags"* ]]
  rm "$FX/tags-fail" "$FX/tags"
  run "$SCRIPTS/app-broker.sh" workflow --sha "$SHA"
  [[ "$output" == *"actions/app-broker@$SHA # pinned"* ]]
  WAAAGH_REPO=me/fork run "$SCRIPTS/app-broker.sh" workflow --sha "$SHA"
  [[ "$output" == *"uses: me/fork/actions/app-broker@$SHA"* ]]
  run "$SCRIPTS/app-broker.sh" workflow --ref nope
  [ "$status" -eq 3 ]
  run "$SCRIPTS/app-broker.sh" workflow --sha abc
  [ "$status" -eq 2 ]
  # Everything above the steps is the same file: triggers, permissions, concurrency.
  t="$ROOT/skills/orchestrate/templates/app-broker.yml" w="$ROOT/.github/workflows/app-broker.yml"
  diff <(sed -n '1,/^    steps:$/p' "$t") <(sed -n '1,/^    steps:$/p' "$w")
  grep -qF 'uses: ./actions/app-broker' "$w"
  for f in "$t" "$w"; do
    grep -qF 'private-key: ${{ secrets.GH_APP_PRIVATE_KEY }}' "$f"
    grep -qF 'allowed-actors: ${{ vars.APP_BROKER_ACTORS }}' "$f"
    grep -qF 'types: [app-broker]' "$f"
  done
}

@test "the broker action keeps the key in the run and checks the head and the App's status" {
  a="$ROOT/actions/app-broker/action.yml"
  grep -qF 'repositories: ${{ github.event.repository.name }}' "$a"
  # Inputs reach the shell through the environment only: no ${{ }} inside any run block.
  spliced=$(awk '/^ +run: \|/ { inrun = 1; ind = match($0, /[^ ]/); next }
    inrun && NF && match($0, /[^ ]/) <= ind { inrun = 0 }
    inrun && /\$\{\{/ { print NR ": " $0 }' "$a")
  [ -z "$spliced" ] || { echo "expression in a run block: $spliced"; false; }
  [ "$(grep -c 'run: |' "$a")" -eq 5 ]
  grep -qF '[[ "$head" == "$SHA" ]]' "$a"
  grep -qF '"$BOT"' "$a"
  grep -qF 'case "$OP" in status | merge | rerun | dispatch)' "$a"
  # rerun (#648): once per run, never a fork's, and the token gets Actions write only for it.
  grep -qF '[[ "$attempt" == 1 ]]' "$a"
  grep -qF '.head_repository.full_name' "$a"
  grep -qF "permission-actions: \${{ (steps.request.outputs.op == 'rerun' || steps.request.outputs.op == 'dispatch') && 'write' || '' }}" "$a"
  grep -qF 'actions/runs/$RUN/rerun-failed-jobs' "$a"
  # dispatch (#659): the same allowlist as app-broker.sh, the branch must exist here, and the file
  # there must declare workflow_dispatch.
  grep -qF '[[ "$WORKFLOW" != app-broker.yml && "$WORKFLOW" != app-broker.yaml ]]' "$a"
  grep -qF '[[ "$REF" == main || ( "$REF" =~ ^work/[A-Za-z0-9._/-]+$ && "$REF" != *..* && "$REF" != */ ) ]]' "$a"
  grep -qF 'repos/$GH_REPO/branches/$REF' "$a"
  grep -qF 'workflow_dispatch([^A-Za-z0-9_-]|$)' "$a"
  grep -qF 'actions/workflows/$WORKFLOW/dispatches" -f ref="$REF"' "$a"
  # Every third-party step is pinned to a commit.
  [ -z "$(grep -E '^ +uses: [^.][^@]*@[^0-9a-f]' "$a")" ]
}

@test "a merge asks for Workflows write only when the PR changes a workflow file" {
  a="$ROOT/actions/app-broker/action.yml"
  grep -qF "permission-workflows: \${{ steps.request.outputs.workflows == 'true' && 'write' || '' }}" "$a"
  # Run the action's own request step against a fake gh.
  awk '/^      run: \|/ { on = 1; next } on && /^    - name:/ { exit } on { sub(/^        /, ""); print }' "$a" >"$FX/request.sh"
  mkdir -p "$FX/rbin"
  cat >"$FX/rbin/gh" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *"/files?"*) [[ ! -e "$FX/files-fail" ]] || exit 1; jq -r "${@: -1}" "$FX/files.json" ;;
  *) cat "$FX/pr.json" ;;
esac
EOF
  chmod +x "$FX/rbin/gh"
  export FX
  request() { # op changed_files files-json
    jq -n --arg s "$SHA" --argjson n "$2" '{state: "open", changed_files: $n, head: {sha: $s, repo: {full_name: "o/r"}}}' >"$FX/pr.json"
    echo "$3" >"$FX/files.json"; : >"$FX/out"
    run env PATH="$FX/rbin:$PATH" GH_REPO=o/r ACTOR=o OWNER=o ALLOWED="" OP="$1" PR=5 SHA="$SHA" STATE=success \
      DESCRIPTION="" METHOD="" RUN="" FULL="" WORKFLOW="" REF="" GITHUB_OUTPUT="$FX/out" RUNNER_TEMP="$FX" bash "$FX/request.sh"
  }
  request merge 1 '[{"filename": "src/a.sh"}, {"filename": "docs/.github/workflows/x.yml"}, {"filename": ".github/dependabot.yml"}]'
  [ "$status" -eq 0 ]; grep -qx workflows=false "$FX/out"
  request merge 2 '[{"filename": "src/a.sh"}, {"filename": ".github/workflows/ci.yml"}]'
  [ "$status" -eq 0 ]; grep -qx workflows=true "$FX/out"
  request merge 1 '[{"filename": "old/ci.yml", "previous_filename": ".github/workflows/ci.yml"}]'
  [ "$status" -eq 0 ]; grep -qx workflows=true "$FX/out"
  request merge 3001 '[{"filename": "src/a.sh"}]'
  [ "$status" -eq 0 ]; grep -qx workflows=true "$FX/out"
  # A status never asks for it, and never lists the files.
  touch "$FX/files-fail"
  request status 1 '[]'
  [ "$status" -eq 0 ]; grep -qx workflows=false "$FX/out"
  request merge 1 '[]'
  [ "$status" -eq 1 ]
  [[ "$output" == *"cannot list the files of PR 5"* ]]
  [ ! -s "$FX/out" ]
}
