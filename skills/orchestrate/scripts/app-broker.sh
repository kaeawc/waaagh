#!/usr/bin/env bash
# Ask the App broker (the app-broker.yml workflow in the target repository, #268; the App is
# tinkworks-bot on tinkworks, waaagh-bot elsewhere) to act
# as the App: post the `orchestrate/review` commit status on a PR's head, or merge the PR at that
# head once the App's own status there is success, re-run a failed workflow run, or start a
# workflow_dispatch workflow on a work/* branch or main (#659). For cloud
# sessions, which must never hold the App's key: this script only dispatches the workflow and reads results; the token is minted and
# used inside the workflow run.
#
# Usage: app-broker.sh status --pr N --sha SHA [--state success|failure|pending|error]
#                             [--description TEXT] [--repo OWNER/REPO]
#        app-broker.sh merge  --pr N --sha SHA [--method squash|merge|rebase] [--repo OWNER/REPO]
#        app-broker.sh rerun  --run ID [--full] [--repo OWNER/REPO]
#        app-broker.sh dispatch --workflow FILE --ref BRANCH [--repo OWNER/REPO]
#        app-broker.sh result --workflow FILE --ref BRANCH [--repo OWNER/REPO]
#        app-broker.sh check  --sha SHA [--repo OWNER/REPO]
#        app-broker.sh workflow [--ref REF | --sha SHA]
#   status  dispatch op=status: the App posts orchestrate/review=STATE (default success) on SHA,
#           which must still be the PR's head when the run starts
#   merge   dispatch op=merge: the run merges PR N at SHA only if the newest orchestrate/review on
#           SHA is success and was posted by the App itself
#   rerun   dispatch op=rerun: the App re-runs the failed jobs of workflow run ID (--full: every
#           job, for a job whose `needs` dependency did not succeed), only while the run is
#           completed, not a success, on its first attempt and not from a fork (#648: the Claude
#           GitHub App has no Actions write, so a cloud session's own rerun-failed-jobs is a 403)
#   dispatch dispatch op=dispatch: the App starts workflow FILE (a file name in .github/workflows)
#           on BRANCH, through workflow_dispatch, so a forward-fix lane can run the post-merge
#           workflow its fix touches on its own branch (#659). BRANCH is work/* or main; the
#           workflow must declare workflow_dispatch at BRANCH, and may not be app-broker.yml
#   result  print the newest workflow_dispatch run of FILE on BRANCH:
#           `<status> <conclusion|-> run=<id> head=<sha> at <created_at> <url>`, or `absent`
#   check   print the newest orchestrate/review on SHA: `<state> by <login> at <time>`, or `absent`
#   workflow print the app-broker.yml a target repository commits as .github/workflows/app-broker.yml:
#           templates/app-broker.yml with the tinkworks/waaagh actions/app-broker action pinned to the
#           commit REF resolves to, or to --sha as given. REF defaults to the newest release tag
#           (vX.Y.Z, cut by release-tag.yml when the action changes), so the pin reads
#           `@<sha> # vX.Y.Z` and the repository's Dependabot (github-actions) bumps it; main until
#           the first release. WAAAGH_REPO overrides tinkworks/waaagh (a fork).
# The request is a `repository_dispatch` event (type app-broker, the request in client_payload),
# which needs only Contents write: a Claude Code cloud session has that, but not the Actions write a
# workflow_dispatch needs. It runs app-broker.yml from the default branch; only the actors in the
# repository variable APP_BROKER_ACTORS (default: the owner) may start it. Sending returns before
# the run does: confirm with `check` (status), a read of the PR (merge) or of the run's
# run_attempt (rerun), or `result` (dispatch: a run whose head is BRANCH's head, created after the
# dispatch) on the next pass.
# Exit: 0 dispatched, or check/result printed | 3 the dispatch was refused, or check/result could
#   not read | 4 check: no orchestrate/review on SHA; result: no workflow_dispatch run | 2 usage
set -euo pipefail
# This script's directory with no subshell or dirname process: every script start pays for it (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"
orch_gh_priority high

op=${1:-}
case "$op" in status | merge | rerun | dispatch | result | check | workflow) shift ;; -h | --help) orch_usage; exit 0 ;; *) orch_usage >&2; exit 2 ;; esac
repo="" pr="" sha="" state=success description="" method=squash ref="" run="" full=false workflow=""
while (($#)); do
  case "$1" in
    --repo) repo=${2:-}; shift 2 ;;
    --pr) pr=${2:-}; shift 2 ;;
    --sha) sha=${2:-}; shift 2 ;;
    --state) state=${2:-}; shift 2 ;;
    --description) description=${2:-}; shift 2 ;;
    --method) method=${2:-}; shift 2 ;;
    --ref) ref=${2:-}; shift 2 ;;
    --run) run=${2:-}; shift 2 ;;
    --full) full=true; shift ;;
    --workflow) workflow=${2:-}; shift 2 ;;
    -h | --help) orch_usage; exit 0 ;;
    *) echo "app-broker.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done
bad() { echo "app-broker.sh: $1" >&2; exit 2; }
if [[ "$op" == workflow ]]; then
  src=${WAAAGH_REPO:-tinkworks/waaagh}
  [[ "$src" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || bad "WAAAGH_REPO must be OWNER/REPO"
  [[ -z "$sha" || -z "$ref" ]] || bad "workflow takes --ref or --sha, not both"
  if [[ -z "$sha" && -z "$ref" ]]; then
    # The newest release tag (vX.Y.Z), so the pin's comment is a version Dependabot can bump; main
    # until the first release.
    tags=$("$here/gh-read.sh" -- api "repos/$src/git/matching-refs/tags/v" --jq '.[].ref' 2>/dev/null) ||
      { echo "app-broker.sh: cannot list the release tags of $src" >&2; exit 3; }
    ref=$(sed -n 's|^refs/tags/\(v[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)$|\1|p' <<<"$tags" |
      sort -V | tail -1)
  fi
  if [[ -z "$sha" ]]; then
    ref=${ref:-main}
    [[ "$ref" =~ ^[A-Za-z0-9._/-]+$ ]] || bad "--ref is not a ref name"
    sha=$("$here/gh-read.sh" -- api "repos/$src/commits/$ref" --jq .sha 2>/dev/null) ||
      { echo "app-broker.sh: cannot resolve $src@$ref" >&2; exit 3; }
  fi
  [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || bad "--sha needs a full 40-character commit SHA"
  sed -e "s|tinkworks/waaagh/actions/app-broker@__WAAAGH_SHA__ # __WAAAGH_REF__|$src/actions/app-broker@$sha # ${ref:-pinned}|" \
    "$here/../templates/app-broker.yml"
  exit 0
fi
if [[ "$op" == rerun ]]; then
  [[ "$run" =~ ^[1-9][0-9]*$ ]] || bad "--run needs a workflow run ID"
elif [[ "$op" == dispatch || "$op" == result ]]; then
  # The allowlist the broker action enforces again (#659): a workflow file by name, never the
  # broker itself, on main or a work/* branch.
  [[ "$workflow" =~ ^[A-Za-z0-9._-]+\.ya?ml$ ]] || bad "--workflow needs a workflow file name (e.g. post-merge.yml)"
  [[ "$workflow" != app-broker.yml && "$workflow" != app-broker.yaml ]] || bad "--workflow may not be the broker itself"
  [[ "$ref" == main || ( "$ref" =~ ^work/[A-Za-z0-9._/-]+$ && "$ref" != *..* && "$ref" != */ ) ]] ||
    bad "--ref must be main or a work/* branch"
else
  [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || bad "--sha needs the full 40-character head SHA"
fi
case "$op" in status | merge) [[ "$pr" =~ ^[1-9][0-9]*$ ]] || bad "--pr needs a pull request number" ;; esac
case "$state" in success | failure | pending | error) ;; *) bad "--state must be success, failure, pending or error" ;; esac
case "$method" in squash | merge | rebase) ;; *) bad "--method must be squash, merge or rebase" ;; esac
((${#description} <= 140)) || bad "--description is over 140 characters"
repo=$(orch_repo "$repo")

if [[ "$op" == check ]]; then
  out=$("$here/gh-read.sh" --json -- api --paginate "repos/$repo/commits/$sha/statuses?per_page=100" 2>/dev/null) ||
    { echo "app-broker.sh: statuses of $sha unreadable" >&2; exit 3; }
  line=$(jq -rs '[.[][]? | select(.context == "orchestrate/review")] | sort_by(.updated_at // .created_at) | last
    | if . == null then "absent" else "\(.state) by \(.creator.login // "?") at \(.updated_at // .created_at)" end' <<<"$out")
  echo "$line"
  [[ "$line" != absent ]] || exit 4
  exit 0
fi

if [[ "$op" == result ]]; then
  out=$("$here/gh-read.sh" --json -- api "repos/$repo/actions/workflows/$workflow/runs?branch=$ref&event=workflow_dispatch&per_page=1" 2>/dev/null) ||
    { echo "app-broker.sh: runs of $workflow on $ref unreadable" >&2; exit 3; }
  line=$(jq -r '.workflow_runs[0] | if . == null then "absent"
    else "\(.status) \(.conclusion // "-") run=\(.id) head=\(.head_sha) at \(.created_at) \(.html_url)" end' <<<"$out")
  echo "$line"
  [[ "$line" != absent ]] || exit 4
  exit 0
fi

if [[ "$op" == rerun ]]; then
  body=$(jq -cn --arg run "$run" --arg full "$full" '{event_type: "app-broker", client_payload: {op: "rerun", run: $run, full: $full}}')
elif [[ "$op" == dispatch ]]; then
  body=$(jq -cn --arg w "$workflow" --arg ref "$ref" '{event_type: "app-broker", client_payload: {op: "dispatch", workflow: $w, ref: $ref}}')
else
  body=$(jq -cn --arg op "$op" --arg pr "$pr" --arg sha "$sha" --arg state "$state" --arg d "$description" --arg m "$method" '
    {event_type: "app-broker", client_payload: ({op: $op, pr: $pr, sha: $sha}
      + (if $op == "status" then {state: $state, description: $d} else {method: $m} end))}')
fi
if ! err=$(gh api -X POST "repos/$repo/dispatches" --input - <<<"$body" 2>&1); then
  echo "app-broker.sh: dispatch refused: ${err:0:300}" >&2
  exit 3
fi
if [[ "$op" == rerun ]]; then
  echo "dispatched rerun run=$run full=$full repo=$repo: confirm on the next pass that run $run's run_attempt is 2 (gh api repos/$repo/actions/runs/$run --jq .run_attempt)"
  exit 0
fi
if [[ "$op" == dispatch ]]; then
  echo "dispatched dispatch workflow=$workflow ref=$ref repo=$repo: read the run on the next pass with app-broker.sh result --repo $repo --workflow $workflow --ref $ref (its head must be $ref's head, created after now)"
  exit 0
fi
echo "dispatched $op pr=$pr sha=${sha:0:12} repo=$repo: confirm with $( [[ "$op" == status ]] && echo "app-broker.sh check --sha $sha" || echo "a read of PR $pr" ) on the next pass"
