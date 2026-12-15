#!/usr/bin/env bats
# travel-cycle.sh (traveling-mode.md, "Hourly cycle"): one orchestrator pass. The store is real git
# (a local bare repository); the sibling scripts the pass composes are stubs in
# ORCHESTRATE_SCRIPTS_DIR (orch_run), answering from fixture files; gh (the writes) is a stub that
# logs. Run: bats travel-cycle.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  T=$BATS_TEST_TMPDIR FX="$T/fx" S="$T/stubs"
  mkdir -p "$FX" "$S" "$T/bin"
  git init -q --bare -b main "$T/store.git"
  git clone -q "$T/store.git" "$T/store" 2>/dev/null
  git -C "$T/store" commit -q --allow-empty -m init && git -C "$T/store" push -q origin HEAD:main
  "$SCRIPTS/travel-store.sh" set-mode traveling --store "$T/store" --repo o/r >/dev/null
  export FX ORCHESTRATE_SCRIPTS_DIR="$S" PATH="$T/bin:$PATH" ORCHESTRATE_NOW=1795200000 ORCHESTRATE_AUTHOR=me
  H40=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa B40=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb C40=cccccccccccccccccccccccccccccccccccccccc
  stub() { printf '#!/usr/bin/env bash\necho "%s $*" >>"$FX/calls"\n%s\n' "$1" "$2" >"$S/$1"; chmod +x "$S/$1"; }
  stub main-health.sh 'cat "$FX/health" 2>/dev/null || true; exit "$(cat "$FX/main-rc" 2>/dev/null || echo 0)"'
  stub pr-ready.sh 'cat "$FX/rows" 2>/dev/null || true'
  stub hold.sh 'case "$1" in list) cat "$FX/holds" 2>/dev/null || true ;; *) cat "$FX/held" 2>/dev/null || true ;; esac'
  stub open-blockers.sh 'n=${@: -1}; [ ! -f "$FX/blocked-$n" ] || { echo "$n BLOCKED by #1"; exit 3; }; echo "$n clear"'
  stub app-broker.sh 'echo dispatched'
  # review-ledger: latest from $FX/ledger-<pr> (a ledger row), inflight from $FX/inflight-<pr>.
  stub review-ledger.sh 'op=$1; shift; pr=""; while (($#)); do [ "$1" = --pr ] && pr=$2; shift; done
case "$op" in latest) cat "$FX/ledger-$pr" 2>/dev/null || exit 3 ;; inflight) cat "$FX/inflight-$pr" 2>/dev/null || true ;; *) ;; esac'
  # gh-issues: issues filtered by --label, as GitHub does.
  stub gh-issues.sh 'l=""; a=("$@"); for ((i = 0; i < ${#a[@]}; i++)); do [ "${a[i]}" != --label ] || l=${a[i+1]}; done
case "$1" in prs-open) cat "$FX/prs.json" ;; issues) { cat "$FX/issues.json" 2>/dev/null || echo "[]"; } |
  jq -c --arg l "$l" "map(select(\$l == \"\" or any(.labels[]?; .name == \$l)))" ;; esac'
  # gh-read: statuses at a head from $FX/statuses-<sha>.json, a PR from $FX/pull-<n>.json.
  stub gh-read.sh 'r=${@: -1}; case "$r" in *"/statuses"*) s=${r#*commits/}; s=${s%%/*}; cat "$FX/statuses-$s.json" 2>/dev/null || echo "[]" ;;
  *"/pulls/"*) cat "$FX/pull-${r##*/}.json" 2>/dev/null || echo "{}" ;;
  *"/pulls?state=closed&head=o:work/"*) h=${r#*head=o:work/}; cat "$FX/closed-${h%%-auto*}.json" 2>/dev/null || echo "[]" ;;
  *"/events"*) i=${r#*issues/}; cat "$FX/events-${i%%/*}.json" 2>/dev/null || echo "[]" ;; *) echo "[]" ;; esac'
  # gh: logs every call; creating an issue answers its number (--jq .number).
  printf '#!/usr/bin/env bash\necho "gh $*" >>"$FX/calls"\ncase "$*" in *"repos/o/r/issues -f title="*) echo 77 ;; esac\n' >"$T/bin/gh"; chmod +x "$T/bin/gh"
  echo '[]' >"$FX/prs.json"
}
cyc() { "$SCRIPTS/travel-cycle.sh" run --repo o/r --store "$T/store" --holder cloud-run:1 "$@"; }
app_status() { # SHA STATE [CREATOR]
  jq -n --arg s "$2" --arg c "${3:-waaagh-bot[bot]}" '[{context: "orchestrate/review", state: $s, creator: {login: $c}, updated_at: "2026-11-21T01:00:00Z"}]' >"$FX/statuses-$1.json"
}
pr() { # N [LABEL] [BRANCH] [BODY]
  jq -c --argjson n "$1" --arg l "${2:-}" --arg b "${3:-work/$1-x}" --arg body "${4:-}" \
    '. + [{number: $n, headRefName: $b, labels: (if $l == "" then [] else [{name: $l}] end), updatedAt: "2026-11-21T00:00:00Z", body: $body, closingIssuesReferences: [], isDraft: false}]' \
    "$FX/prs.json" >"$FX/p" && mv "$FX/p" "$FX/prs.json"
}
calls() { [ -f "$FX/calls" ] || { echo 0; return; }; grep -cF -- "$1" "$FX/calls" || true; }

@test "a local mode or a held lease skips the pass without acting" {
  "$SCRIPTS/travel-store.sh" set-mode local --store "$T/store" --repo o/r >/dev/null
  run cyc
  [ "$status" -eq 0 ]
  [ "$output" = "pass merged=0 reviews=0 repairs=0 dispatched=0 main=unknown skipped=mode-local" ]
  "$SCRIPTS/travel-store.sh" set-mode traveling --store "$T/store" --repo o/r >/dev/null
  "$SCRIPTS/travel-store.sh" lease take --holder host --store "$T/store" --repo o/r >/dev/null
  run cyc
  [ "$output" = "pass merged=0 reviews=0 repairs=0 dispatched=0 main=unknown skipped=lease-held" ]
  [ "$(calls main-health)" -eq 0 ]
}

@test "another repository's push during the pass costs nothing; a lease that stays held is reported" {
  git clone -q "$T/store.git" "$T/other" 2>/dev/null
  # The push lands in the middle of the pass, after the lease is taken.
  stub main-health.sh '"$REAL/travel-store.sh" journal --actor x --action n --push --store "$OTHER" --repo o/other >/dev/null'
  REAL="$SCRIPTS" OTHER="$T/other" run cyc
  [ "$status" -eq 0 ]
  [[ "$output" == *"pass merged=0 "*"main=green" ]]
  [[ "$(git -C "$T/store.git" show main:o__r/LEASE)" == "holder=none "* ]]
  [[ "$(git -C "$T/store.git" show main:o__r/journal.tsv)" == *$'\tpass\t'* ]]
  # The store stops taking pushes after the lease: the summary says the lease is still held.
  git -C "$T/store.git" config core.hooksPath "$T/store.git/hooks"   # test_helper turns hooks off
  stub main-health.sh 'printf "#!/bin/sh\nexit 1\n" >"$BARE/hooks/pre-receive"; chmod +x "$BARE/hooks/pre-receive"'
  BARE="$T/store.git" run cyc
  [ "$status" -eq 0 ]
  [[ "$output" == *"pass merged=0 "*"main=green store=lease-not-released" ]]
  # And a lease that cannot be taken says why.
  run cyc --holder cloud-run:1
  [[ "$output" == *"push failed"*"skipped=store-unwritable" ]]
}

@test "merge: only READY, App success at the head, ledger ship, no repair, not held; then the lease is released" {
  # pr-ready.sh prints heads abbreviated to 9 characters; the merge reads the full SHA from the PR.
  printf '5\tREADY\t%s\tMERGEABLE\t3\t-\n6\tREADY\t%s\tMERGEABLE\t3\t-\n7\tREADY\t%s\tMERGEABLE\t3\t-\n' "${H40:0:9}" "${B40:0:9}" "${C40:0:9}" >"$FX/rows"
  for p in 5:$H40 6:$B40 7:$C40; do jq -n --arg s "${p#*:}" '{head: {sha: $s}}' >"$FX/pull-${p%%:*}.json"; done
  app_status "$H40" success; app_status "$B40" success "someone"; app_status "$C40" success
  app_status "${H40:0:9}" success; app_status "${B40:0:9}" success "someone"; app_status "${C40:0:9}" success
  printf 'x\t5\tship\t%s\t-\n' "$H40" >"$FX/ledger-5"
  printf 'x\t7\tship\t%s\t-\n' "$C40" >"$FX/ledger-7"; echo 7 >"$FX/held"
  pr 5; pr 6; pr 7
  run cyc
  [ "$status" -eq 0 ]
  [[ "$output" == *"merge requested #5"* ]]
  [[ "$output" == *"pass merged=1 "*"main=green" ]]
  grep -qx "app-broker.sh merge --repo o/r --pr 5 --sha $H40" "$FX/calls"
  [ "$(calls 'app-broker.sh merge --repo o/r --pr 6')" -eq 0 ]   # status from someone else: no verdict
  [ "$(calls 'app-broker.sh merge --repo o/r --pr 7')" -eq 0 ]   # held
  # PR 6 has no App verdict at its head: it gets a review label instead.
  grep -qxF 'gh api -X POST repos/o/r/issues/6/labels -f labels[]=cloud-review' "$FX/calls"
  git -C "$T/store" pull -q --ff-only
  [[ "$(cat "$T/store/o__r/LEASE")" == "holder=none"* ]]
  grep -q $'\tmerge-request\tpr=5 ' "$T/store/o__r/journal.tsv"
  # The next pass confirms the earlier request once GitHub shows it merged.
  echo 1 >"$FX/main-rc"; : >"$FX/calls"; echo '{"merged": true, "state": "closed"}' >"$FX/pull-5.json"
  run cyc
  [[ "$output" == *"merged #5 (confirmed)"* && "$output" == *"main=red" ]]
}

@test "forward-fix: a red main still merges a READY shipped PR and still files the main-red issue" {
  echo 1 >"$FX/main-rc"
  echo 'red abc1234 CI=failure(111)' >"$FX/health"
  printf '5\tREADY\t%s\tMERGEABLE\t3\t-\n6\tBLOCK\t%s\tMERGEABLE\t2\tfail:build\n' "${H40:0:9}" "${B40:0:9}" >"$FX/rows"
  for p in 5:$H40 6:$B40; do jq -n --arg s "${p#*:}" '{head: {sha: $s}}' >"$FX/pull-${p%%:*}.json"; done
  for s in "$H40" "${H40:0:9}" "$B40" "${B40:0:9}"; do app_status "$s" success; done
  printf 'x\t5\tship\t%s\t-\n' "$H40" >"$FX/ledger-5"; printf 'x\t6\tship\t%s\t-\n' "$B40" >"$FX/ledger-6"
  pr 5; pr 6
  run cyc
  [ "$status" -eq 0 ]
  grep -qx "app-broker.sh merge --repo o/r --pr 5 --sha $H40" "$FX/calls"
  [[ "$output" == *"merge requested #5"* ]]
  [[ "$output" == *"pass merged=1 "*"main=red" ]]
  # The PR's own checks red: still no merge, main red or not.
  [ "$(calls 'app-broker.sh merge --repo o/r --pr 6')" -eq 0 ]
  # The main-red issue is filed as before: the one fix lane's claim.
  grep -q ' -f labels\[\]=main-red -f labels\[\]=cloud-triage --jq .number$' "$FX/calls"
  [[ "$output" == *"main-red issue #77 runs=111"* ]]
  # main unknown merges too.
  echo 2 >"$FX/main-rc"; : >"$FX/health"; : >"$FX/calls"
  run cyc
  [[ "$output" == *"main=unknown" ]]
  [ "$(calls 'app-broker.sh merge --repo o/r --pr 5')" -eq 1 ]
}

@test "merge: a PR whose head moved past the READY row's abbreviated head, or is unreadable, is not merged" {
  printf '5\tREADY\t%s\tMERGEABLE\t3\t-\n6\tREADY\t%s\tMERGEABLE\t3\t-\n' "${H40:0:9}" "${B40:0:9}" >"$FX/rows"
  jq -n --arg s "$C40" '{head: {sha: $s}}' >"$FX/pull-5.json"   # moved on
  for s in "$H40" "${H40:0:9}" "$B40" "${B40:0:9}"; do app_status "$s" success; done
  printf 'x\t5\tship\t%s\t-\n' "$H40" >"$FX/ledger-5"; printf 'x\t6\tship\t%s\t-\n' "$B40" >"$FX/ledger-6"
  pr 5; pr 6
  run cyc
  [ "$status" -eq 0 ]
  [ "$(calls 'app-broker.sh merge')" -eq 0 ]
  [[ "$output" == *"pass merged=0 "* ]]
}

@test "review, repair and dispatch labels respect their caps, the busy target and blockers" {
  printf '10\tREADY\t%s\tMERGEABLE\t3\t-\n11\tBLOCK\t%s\tMERGEABLE\t2\tfail:lint\n12\tBLOCK\t%s\tCONFLICTING\t3\t-\n13\tBLOCK\t%s\tMERGEABLE\t3\tthreads=1\n' "$H40" "$B40" "$C40" "$C40" >"$FX/rows"
  pr 10; pr 11; pr 12; pr 13
  jq -n '[{number: 20, labels: [{name: "cloud-ready"}]}, {number: 21, labels: [{name: "cloud-ready"}]},
          {number: 22, labels: [{name: "cloud-ready"}, {name: "cloud-dispatched"}]}, {number: 23, labels: []}]' >"$FX/issues.json"
  touch "$FX/blocked-21"
  run cyc --busy 4
  [ "$status" -eq 0 ]
  grep -qxF 'gh api -X POST repos/o/r/issues/10/labels -f labels[]=cloud-review' "$FX/calls"
  grep -qxF 'gh api -X POST repos/o/r/issues/11/labels -f labels[]=cloud-repair' "$FX/calls"
  grep -qxF 'gh api -X POST repos/o/r/issues/12/labels -f labels[]=cloud-repair' "$FX/calls"
  grep -qxF 'gh api -X POST repos/o/r/issues/13/labels -f labels[]=cloud-repair' "$FX/calls"   # threads only
  grep -qxF 'gh api -X POST repos/o/r/issues/20/labels -f labels[]=cloud-dispatch' "$FX/calls"
  [ "$(calls 'issues/21/labels')" -eq 0 ]          # open blocker
  [ "$(calls 'issues/22/labels')" -eq 0 ]          # already dispatched
  [ "$(calls 'issues/23/labels')" -eq 0 ]          # not cloud-ready
  [[ "$output" == *"pass merged=0 reviews=1 repairs=3 dispatched=1 main=green" ]]
  grep -q 'review-ledger.sh repair --repo o/r --pr 11 --session label:cloud-repair' "$FX/calls"
  # Busy: 1 review + 2 repairs + 1 dispatched issue already live = 4 >= --busy 4: no more dispatch.
  # (22's cloud-dispatched stays: its work/22-auto PR is open.)
  pr 50 "" work/22-auto
  : >"$FX/calls"
  pr 30 cloud-review; pr 31 cloud-repair; pr 32 cloud-repair
  jq '. + [{number: 24, labels: [{name: "cloud-ready"}]}]' "$FX/issues.json" >"$FX/i" && mv "$FX/i" "$FX/issues.json"
  jq '(.[] | select(.number == 20) | .labels) += [{name: "cloud-dispatch"}]' "$FX/issues.json" >"$FX/i" && mv "$FX/i" "$FX/issues.json"
  run cyc --busy 4
  [ "$(calls 'issues/24/labels')" -eq 0 ]
  # A repair added within the hour is not added again.
  [ "$(calls 'issues/11/labels -f labels[]=cloud-repair')" -eq 0 ]
}

@test "a repair whose worker left no REPAIR-END is ended once its label is gone and it is stale" {
  # 90: label gone, old. 91: still labelled. 92: label gone, but recent. 93: not an open PR.
  # 94: a local session's repair, which only that session ends.
  pr 90; pr 91 cloud-repair; pr 92; pr 94
  printf '90\tlabel:cloud-repair\t2026-11-20T00:00:00Z\n91\tlabel:cloud-repair\t2026-11-20T00:00:00Z\n92\tlabel:cloud-repair\t%s\n93\tlabel:cloud-repair\t2026-11-20T00:00:00Z\n94\tsess_1\t2026-11-20T00:00:00Z\n' \
    "$(jq -rn '1795200000 - 3600 | todateiso8601')" >"$FX/inflight-"
  run cyc --dry-run
  [[ "$output" == *"would end the repair on #90"* ]]
  [ "$(calls 'review-ledger.sh repaired')" -eq 0 ]
  run cyc
  [ "$status" -eq 0 ]
  [ "$(calls 'review-ledger.sh repaired')" -eq 1 ]
  [ "$(calls 'review-ledger.sh repaired --repo o/r --pr 90 --session label:cloud-repair')" -eq 1 ]
  grep -q $'\trepair-ended\titem=90 ' "$T/store/o__r/journal.tsv"
}

@test "stale worker labels are removed; attribution lines are stripped from worker PRs" {
  pr 40 cloud-review work/40-auto $'Fixes #3\n\nCo-Authored-By: Someone <x@y>\n🤖 Generated with [Claude Code](https://claude.ai/code)'
  jq '(.[] | select(.number == 40) | .updatedAt) = "2026-11-20T00:00:00Z"' "$FX/prs.json" >"$FX/p" && mv "$FX/p" "$FX/prs.json"
  run cyc
  [[ "$output" == *"stale cloud-review on #40"* ]]
  grep -qxF 'gh api -X DELETE repos/o/r/issues/40/labels/cloud-review' "$FX/calls"
  grep -q 'gh api -X PATCH repos/o/r/pulls/40 -f body=Fixes #3' "$FX/calls"
  [ "$(calls 'Co-Authored-By')" -eq 0 ]
}

@test "--dry-run takes no lease and writes nothing; it says what it would do" {
  printf '5\tREADY\t%s\tMERGEABLE\t3\t-\n6\tREADY\t%s\tMERGEABLE\t3\t-\n' "$H40" "$B40" >"$FX/rows"
  app_status "$H40" success; printf 'x\t5\tship\t%s\t-\n' "$H40" >"$FX/ledger-5"; pr 5; pr 6; jq -n --arg s "$H40" '{head: {sha: $s}}' >"$FX/pull-5.json"
  run cyc --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"would app-broker.sh merge --pr 5 --sha $H40"* ]]
  [[ "$output" == *"would gh api -X POST repos/o/r/issues/6/labels -f labels[]=cloud-review"* ]]
  [ "$(calls 'app-broker.sh merge')" -eq 0 ]
  [ "$(grep -c '^gh ' "$FX/calls" 2>/dev/null || true)" = 0 ] || [ ! -f "$FX/calls" ]
  git -C "$T/store" pull -q --ff-only
  [ ! -f "$T/store/o__r/LEASE" ]
  [ "$(grep -c . "$T/store/o__r/journal.tsv")" -eq 1 ]   # only set-mode's row
}

@test "usage" {
  run "$SCRIPTS/travel-cycle.sh" run --repo o/r --store "$T/store"
  [ "$status" -eq 2 ]
  run cyc --merge-cap x
  [ "$status" -eq 2 ]
  run "$SCRIPTS/travel-cycle.sh" go
  [ "$status" -eq 2 ]
}

@test "readiness ignores orchestrate/review, the status this pass requests and checks itself (#610)" {
  run cyc
  [ "$status" -eq 0 ]
  grep -q -- '^pr-ready.sh --repo o/r --ignore-check orchestrate/review --judged --answered-threads --author me --author app/dependabot$' "$FX/calls"
}

@test "a repaired PR held until review-ship is labelled for review; other holds are not" {
  # pr-ready.sh shows a held PR as SKIP. A repair holds its PR until a review says ship, so the
  # review must still be asked for, or the hold never lifts.
  printf '40\tSKIP\t%s\tMERGEABLE\t8\thold ready-but-skipped\n41\tSKIP\t%s\tMERGEABLE\t8\thold ready-but-skipped\n42\tSKIP\t%s\tMERGEABLE\t2\thold\n' "$H40" "$B40" "$C40" >"$FX/rows"
  pr 40; pr 41; pr 42
  printf '40\n41\n42\n' >"$FX/held"
  printf '40\treview-ship\t2026-11-21T00:00:00Z\t0\treview repairing\n41\towner\t2026-11-21T00:00:00Z\t0\tby hand\n42\treview-ship\t2026-11-21T00:00:00Z\t0\treview repairing\n' >"$FX/holds"
  run cyc
  [ "$status" -eq 0 ]
  grep -qxF 'gh api -X POST repos/o/r/issues/40/labels -f labels[]=cloud-review' "$FX/calls"
  [ "$(calls 'issues/41/labels')" -eq 0 ]          # held by hand: not ours to review past
  [ "$(calls 'issues/42/labels')" -eq 0 ]          # held and not otherwise ready (checks failing)
  [[ "$output" == *"pass merged=0 reviews=1 "* ]]
  # Held PRs still never merge, even with App success at the head.
  app_status "$H40" success
  echo "x	40	ship	$H40	-" >"$FX/ledger-40"
  run cyc
  [ "$(calls 'app-broker.sh merge')" -eq 0 ]
}

@test "main red: one main-red issue with cloud-triage per set of red runs; a new set comments and re-labels" {
  echo 1 >"$FX/main-rc"
  echo 'red abc1234 CI=failure(111) Lint=failure(222)' >"$FX/health"
  run cyc
  [ "$status" -eq 0 ]
  grep -q '^gh api -X POST repos/o/r/issues -f title=main is red: CI,Lint -f body=' "$FX/calls"
  grep -q ' -f labels\[\]=main-red -f labels\[\]=cloud-triage --jq .number$' "$FX/calls"
  grep -q 'actions/runs/111' "$FX/calls"
  [[ "$output" == *"main-red issue #77 runs=111,222"* ]]
  [[ "$(cat "$T/store/o__r/journal.tsv")" == *$'\tmain-red\tissue=77 runs=111,222'* ]]
  # The same red runs on the next pass: nothing filed, nothing labelled.
  : >"$FX/calls"
  run cyc
  [ "$(calls 'repos/o/r/issues')" -eq 0 ]
  # New red runs while the issue is open: a comment and cloud-triage again on that issue.
  : >"$FX/calls"
  echo 'red def5678 CI=failure(333)' >"$FX/health"
  jq -n '[{number: 77, labels: [{name: "main-red"}]}]' >"$FX/issues.json"
  run cyc
  grep -q '^gh api -X POST repos/o/r/issues/77/comments -f body=' "$FX/calls"
  grep -qxF 'gh api -X POST repos/o/r/issues/77/labels -f labels[]=cloud-triage' "$FX/calls"
  [ "$(calls 'issues -f title=')" -eq 0 ]
  # Green files nothing.
  : >"$FX/calls"; echo 0 >"$FX/main-rc"; echo 'green abc' >"$FX/health"
  run cyc
  [ "$(calls 'repos/o/r/issues/77')" -eq 0 ]
}

@test "a fix-first verdict at the head gets one cloud-repair per head, with all checks green (#647)" {
  # A fix-first review is a failing orchestrate/review status, not a failing check run, and
  # readiness ignores that status: the row is READY (or SKIP review:fix-first once the ledger
  # mirrors it), never BLOCK fail:. 50 READY and 51 SKIP review:fix-first, both App failure at the
  # head; 52 App success; 53 failure from someone else; 54 a fork; 55 held by hand.
  printf '50\tREADY\t%s\tMERGEABLE\t3\t-\n51\tSKIP\t%s\tMERGEABLE\t3\treview:fix-first\tREADY\n52\tREADY\t%s\tMERGEABLE\t3\t-\n' "${H40:0:9}" "${B40:0:9}" "${C40:0:9}" >"$FX/rows"
  printf '53\tREADY\tddddddddd\tMERGEABLE\t3\t-\n54\tSKIP\teeeeeeeee\tMERGEABLE\t3\tfork\t-\n55\tSKIP\tfffffffff\tMERGEABLE\t3\thold ready-but-skipped\tREADY\n' >>"$FX/rows"
  app_status "${H40:0:9}" failure; app_status "${B40:0:9}" failure; app_status "${C40:0:9}" success
  app_status ddddddddd failure someone; app_status eeeeeeeee failure; app_status fffffffff failure
  echo 55 >"$FX/held"; printf '55\towner\t2026-11-21T00:00:00Z\t0\tby hand\n' >"$FX/holds"
  pr 50; pr 51; pr 52; pr 53; pr 54; pr 55
  run cyc
  [ "$status" -eq 0 ]
  grep -qxF 'gh api -X POST repos/o/r/issues/50/labels -f labels[]=cloud-repair' "$FX/calls"
  grep -qxF 'gh api -X POST repos/o/r/issues/51/labels -f labels[]=cloud-repair' "$FX/calls"
  grep -q 'review-ledger.sh repair --repo o/r --pr 50 --session label:cloud-repair' "$FX/calls"
  for n in 52 53 54 55; do [ "$(calls "issues/$n/labels -f labels[]=cloud-repair")" -eq 0 ]; done
  [ "$(calls 'app-broker.sh merge')" -eq 0 ]
  [[ "$output" == *"repairs=2 "* ]]
  grep -q $'\tlabel\titem=50 label=cloud-repair head='"${H40:0:9}" "$T/store/o__r/journal.tsv"
  # The repair session removed its label but pushed nothing: the same head is never labelled again,
  # even after the hour has passed.
  : >"$FX/calls"
  export ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 7200))
  run cyc
  [ "$(calls 'labels[]=cloud-repair')" -eq 0 ]
  [[ "$output" == *"repairs=0 "* ]]
  # A new head, held until review-ship by the repair, comes back fix-first: one more repair.
  printf '50\tSKIP\t%s\tMERGEABLE\t3\thold ready-but-skipped\tREADY\n' "${C40:0:9}" >"$FX/rows"
  app_status "${C40:0:9}" failure
  echo 50 >"$FX/held"; printf '50\treview-ship\t2026-11-21T00:00:00Z\t0\treview repairing\n' >"$FX/holds"
  run cyc
  grep -qxF 'gh api -X POST repos/o/r/issues/50/labels -f labels[]=cloud-repair' "$FX/calls"
  [[ "$output" == *"repairs=1 "* ]]
}

@test "cloud-dispatched: a merged Part-of PR clears it, an open PR keeps it, a stale one with no PR is cleared" {
  # 60: its work/60-auto PR merged ("Part of #60"), the issue still open. 61: its PR is open.
  # 62: no PR and idle past --stale-hours. 63: no PR, updated within the hour.
  jq -n '[{number: 60, labels: [{name: "cloud-ready"}, {name: "cloud-dispatched"}], updatedAt: "2026-11-21T00:00:00Z"},
          {number: 61, labels: [{name: "cloud-ready"}, {name: "cloud-dispatched"}], updatedAt: "2026-11-20T00:00:00Z"},
          {number: 62, labels: [{name: "cloud-ready"}, {name: "cloud-dispatched"}], updatedAt: "2026-11-20T00:00:00Z"},
          {number: 63, labels: [{name: "cloud-ready"}, {name: "cloud-dispatched"}], updatedAt: "2026-11-21T00:00:00Z"}]' >"$FX/issues.json"
  echo '[{"number": 70, "merged_at": "2026-11-20T23:00:00Z"}]' >"$FX/closed-60.json"
  # No dispatch of 60 in the journal: its label's timeline event dates the dispatch, before the merge.
  echo '[{"event": "labeled", "label": {"name": "cloud-dispatched"}, "created_at": "2026-11-20T20:00:00Z"}]' >"$FX/events-60.json"
  echo '[{"number": 72, "merged_at": null}]' >"$FX/closed-62.json"   # closed unmerged: no PR left
  pr 71 "" work/61-auto
  export ORCHESTRATE_NOW=1795222800   # 2026-11-21T01:00:00Z
  run cyc
  [ "$status" -eq 0 ]
  grep -qxF 'gh api -X DELETE repos/o/r/issues/60/labels/cloud-dispatched' "$FX/calls"
  [[ "$output" == *"cloud-dispatched on #60: PR #70 merged, removed"* ]]
  [ "$(calls 'issues/61/labels')" -eq 0 ]          # its PR is open
  grep -qxF 'gh api -X DELETE repos/o/r/issues/62/labels/cloud-dispatched' "$FX/calls"
  [[ "$output" == *"stale cloud-dispatched on #62"* ]]
  [ "$(calls 'issues/63/labels')" -eq 0 ]          # no PR yet, but not stale
  [ "$(calls 'labels/cloud-ready')" -eq 0 ]        # cloud-ready is kept
  # Both cleared issues are candidates again in the same pass.
  grep -qxF 'gh api -X POST repos/o/r/issues/60/labels -f labels[]=cloud-dispatch' "$FX/calls"
  grep -qxF 'gh api -X POST repos/o/r/issues/62/labels -f labels[]=cloud-dispatch' "$FX/calls"
  [[ "$output" == *" dispatched=2 "* ]]
  git -C "$T/store" pull -q --ff-only
  grep -q $'\tlabel-cleared\titem=60 label=cloud-dispatched pr=70 merged' "$T/store/o__r/journal.tsv"
  grep -q $'\tlabel-stale\titem=62 label=cloud-dispatched' "$T/store/o__r/journal.tsv"
}

@test "a held or review-flagged PR that conflicts or fails is labelled for repair, once per head" {
  # pr-ready.sh --judged column 7 keeps the BLOCK a SKIP row hides. 80 held and conflicting; 81
  # review:stale and failing; 82 held and only pending; 83 a label exclusion that conflicts; 84
  # held by the owner's hand and conflicting: never repaired.
  printf '80\tSKIP\t%s\tCONFLICTING\t3\thold\tBLOCK conflict\n81\tSKIP\t%s\tMERGEABLE\t2\treview:stale\tBLOCK fail:build\n' "${H40:0:9}" "${B40:0:9}" >"$FX/rows"
  printf '82\tSKIP\t%s\tMERGEABLE\t2\thold\tWAIT\n83\tSKIP\tddddddddd\tCONFLICTING\t3\tlabel:deps\tBLOCK conflict\n' "${C40:0:9}" >>"$FX/rows"
  printf '84\tSKIP\teeeeeeeee\tCONFLICTING\t3\thold\tBLOCK conflict\n' >>"$FX/rows"
  # 85 review:rethink and 86 review:fixing, both conflicting: not repaired. 87 review:fix-first and
  # failing, with a repair in flight. 88 held until review-ship, but carrying the owner's hold label.
  printf '85\tSKIP\t111111111\tCONFLICTING\t3\treview:rethink\tBLOCK conflict\n86\tSKIP\t222222222\tCONFLICTING\t3\treview:fixing\tBLOCK conflict\n' >>"$FX/rows"
  printf '87\tSKIP\t333333333\tMERGEABLE\t2\treview:fix-first\tBLOCK fail:build\n88\tSKIP\t444444444\tCONFLICTING\t3\thold\tBLOCK conflict\n' >>"$FX/rows"
  printf '87\tlabel:cloud-repair\t2026-11-20T00:00:00Z\n' >"$FX/inflight-87"
  pr 80; pr 81; pr 82; pr 83; pr 84; pr 85; pr 86; pr 87; pr 88 hold
  printf '80\n82\n84\n88\n' >"$FX/held"
  printf '80\treview-ship\t2026-11-21T00:00:00Z\t0\treview repairing\n82\treview-ship\t2026-11-21T00:00:00Z\t0\treview repairing\n84\towner\t2026-11-21T00:00:00Z\t0\tby hand\n88\treview-ship\t2026-11-21T00:00:00Z\t0\treview repairing\n' >"$FX/holds"
  run cyc
  [ "$status" -eq 0 ]
  grep -qxF 'gh api -X POST repos/o/r/issues/80/labels -f labels[]=cloud-repair' "$FX/calls"
  grep -qxF 'gh api -X POST repos/o/r/issues/81/labels -f labels[]=cloud-repair' "$FX/calls"
  [ "$(calls 'issues/82/labels')" -eq 0 ]
  [ "$(calls 'issues/83/labels')" -eq 0 ]
  [ "$(calls 'issues/84/labels')" -eq 0 ]          # the owner's hold: never repaired
  for n in 85 86 87 88; do [ "$(calls "issues/$n/labels")" -eq 0 ]; done
  grep -q 'review-ledger.sh repair --repo o/r --pr 80 --session label:cloud-repair' "$FX/calls"
  [[ "$output" == *"repairs=2 "* ]]
  [ "$(calls 'app-broker.sh merge')" -eq 0 ]
  # The same head two hours later: not labelled again.
  : >"$FX/calls"; export ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 7200))
  run cyc
  [ "$(calls 'labels[]=cloud-repair')" -eq 0 ]
}

@test "a BLOCK row held up only by unresolved review threads is labelled for repair, once per head" {
  printf '90\tBLOCK\t%s\tMERGEABLE\t3\tthreads=2\n91\tBLOCK\t%s\tMERGEABLE\t3\tthreads=unknown\n92\tBLOCK\t%s\tMERGEABLE\t3\tpolicy=unknown threads=1\n' "${H40:0:9}" "${B40:0:9}" "${C40:0:9}" >"$FX/rows"
  pr 90; pr 91; pr 92
  run cyc
  [ "$status" -eq 0 ]
  grep -qxF 'gh api -X POST repos/o/r/issues/90/labels -f labels[]=cloud-repair' "$FX/calls"
  [ "$(calls 'issues/91/labels')" -eq 0 ]          # unreadable threads are no repair
  [ "$(calls 'issues/92/labels')" -eq 0 ]          # not threads only
  [[ "$output" == *"repairs=1 "* ]]
  # No review-ship hold: once the threads are answered the PR goes READY and to review.
  [ "$(calls 'review-ledger.sh repair')" -eq 0 ]
  : >"$FX/calls"; export ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 7200))
  run cyc
  [ "$(calls 'labels[]=cloud-repair')" -eq 0 ]
}

@test "Dependabot PRs get rows and go through the same review and merge rules" {
  # pr-ready.sh answers Dependabot's PRs only when asked for that author.
  stub pr-ready.sh 'case "$*" in *"--author app/dependabot"*) cat "$FX/rows" ;; esac'
  printf '95\tREADY\t%s\tMERGEABLE\t3\t-\n96\tREADY\t%s\tMERGEABLE\t3\t-\n' "${H40:0:9}" "${B40:0:9}" >"$FX/rows"
  pr 95 "" dependabot/npm/x; pr 96 "" dependabot/npm/y
  for p in 95:$H40 96:$B40; do jq -n --arg s "${p#*:}" '{head: {sha: $s}}' >"$FX/pull-${p%%:*}.json"; done
  app_status "$H40" success; app_status "${H40:0:9}" success
  run cyc
  [ "$status" -eq 0 ]
  grep -qxF 'gh api -X POST repos/o/r/issues/96/labels -f labels[]=cloud-review' "$FX/calls"
  # App success at the head but no ship in the ledger: no merge shortcut.
  [ "$(calls 'app-broker.sh merge')" -eq 0 ]
  printf 'x\t95\tship\t%s\t-\n' "$H40" >"$FX/ledger-95"
  run cyc
  grep -qx "app-broker.sh merge --repo o/r --pr 95 --sha $H40" "$FX/calls"
}

@test "pin: a READY PR with App success and a ship verdict merges exactly as before" {
  printf '5\tREADY\t%s\tMERGEABLE\t3\t-\t-\n' "${H40:0:9}" >"$FX/rows"
  jq -n --arg s "$H40" '{head: {sha: $s}}' >"$FX/pull-5.json"
  app_status "$H40" success; app_status "${H40:0:9}" success
  printf 'x\t5\tship\t%s\t-\n' "$H40" >"$FX/ledger-5"
  pr 5
  run cyc
  [ "$status" -eq 0 ]
  [ "$(grep -c '^app-broker.sh ' "$FX/calls")" -eq 1 ]
  grep -qx "app-broker.sh merge --repo o/r --pr 5 --sha $H40" "$FX/calls"
  [ "$(calls 'labels[]=')" -eq 0 ]
  [[ "$output" == *"pass merged=1 reviews=0 repairs=0 dispatched=0 main=green" ]]
}

@test "the App login: tinkworks-bot[bot] on a tinkworks repository, waaagh-bot[bot] elsewhere, ORCHESTRATE_APP_LOGIN over both" {
  printf '5\tREADY\t%s\tMERGEABLE\t3\t-\t-\n' "${H40:0:9}" >"$FX/rows"
  jq -n --arg s "$H40" '{head: {sha: $s}}' >"$FX/pull-5.json"
  printf 'x\t5\tship\t%s\t-\n' "$H40" >"$FX/ledger-5"
  pr 5
  # On o/r, a success from tinkworks-bot is not the App's: no merge, a review label instead.
  app_status "$H40" success 'tinkworks-bot[bot]'; app_status "${H40:0:9}" success 'tinkworks-bot[bot]'
  run cyc
  [ "$status" -eq 0 ]
  [ "$(calls 'app-broker.sh merge')" -eq 0 ]
  grep -qxF 'gh api -X POST repos/o/r/issues/5/labels -f labels[]=cloud-review' "$FX/calls"
  # ORCHESTRATE_APP_LOGIN names it: the same status merges.
  : >"$FX/calls"
  ORCHESTRATE_APP_LOGIN='tinkworks-bot[bot]' run cyc
  [ "$status" -eq 0 ]
  grep -qx "app-broker.sh merge --repo o/r --pr 5 --sha $H40" "$FX/calls"
  # On a tinkworks repository (any case) it is the default; waaagh-bot's status no longer counts there.
  "$SCRIPTS/travel-store.sh" set-mode traveling --store "$T/store" --repo TinkWorks/r >/dev/null
  app_status "$H40" success; app_status "${H40:0:9}" success
  : >"$FX/calls"
  run cyc --repo TinkWorks/r
  [ "$status" -eq 0 ]
  [ "$(calls 'app-broker.sh merge')" -eq 0 ]
  app_status "$H40" success 'tinkworks-bot[bot]'; app_status "${H40:0:9}" success 'tinkworks-bot[bot]'
  : >"$FX/calls"
  run cyc --repo TinkWorks/r
  [ "$status" -eq 0 ]
  grep -qx "app-broker.sh merge --repo TinkWorks/r --pr 5 --sha $H40" "$FX/calls"
  app_status "$H40" success; app_status "${H40:0:9}" success
  # --app still wins over everything.
  : >"$FX/calls"
  ORCHESTRATE_APP_LOGIN='tinkworks-bot[bot]' run cyc --app 'waaagh-bot[bot]'
  grep -qx "app-broker.sh merge --repo o/r --pr 5 --sha $H40" "$FX/calls"
}

ready_issues() { # FIRST LAST: cloud-ready issues FIRST..LAST, appended to the issue list
  [ -f "$FX/issues.json" ] || echo '[]' >"$FX/issues.json"
  jq --argjson a "$1" --argjson b "$2" '. + [range($a; $b + 1) | {number: ., labels: [{name: "cloud-ready"}]}]' "$FX/issues.json" >"$FX/i" && mv "$FX/i" "$FX/issues.json"
}
unrouted() { # N [LABEL]...: an open issue with these labels and no route
  local n=$1; shift
  [ -f "$FX/issues.json" ] || echo '[]' >"$FX/issues.json"
  jq --argjson n "$n" '. + [{number: $n, author: {login: "me"}, assignees: [], labels: ($ARGS.positional | map({name: .}))}]' --args "$@" <"$FX/issues.json" >"$FX/i" && mv "$FX/i" "$FX/issues.json"
}

@test "route: low cloud-ready supply files one route-request for worker-triage with the oldest unrouted issues (#672)" {
  # 3 cloud-ready, all dispatched at --busy 10: supply 0 < 20. Unrouted: 40..52; routed or skipped
  # ones (needs-local, hive-ready, epic, main-red) never go in the batch.
  ready_issues 1 3
  for n in 52 51 50 49 48 47 46 45 44 43 42 41 40; do unrouted "$n" lint-parity; done
  unrouted 30 needs-local:research; unrouted 31 hive-ready; unrouted 32 epic; unrouted 33 main-red
  run cyc
  [ "$status" -eq 0 ]
  [[ "$output" == *"route-request issue #77 supply=0 batch=40,41,42,43,44,45,46,47,48,49"* ]]
  grep -q '^gh api -X POST repos/o/r/issues -f title=Route unrouted issues (traveling mode) -f body=' "$FX/calls"
  grep -q ' -f labels\[\]=route-request -f labels\[\]=cloud-triage --jq .number$' "$FX/calls"
  grep -q 'at most 10: 40,41,42,43,44,45,46,47,48,49$' "$FX/calls"
  [[ "$output" == *"pass merged=0 reviews=0 repairs=0 dispatched=3 main=green" ]]   # the summary is unchanged
  git -C "$T/store" pull -q --ff-only
  grep -q $'\troute-request\tissue=77 supply=0 batch=40,41,42,43,44,45,46,47,48,49$' "$T/store/o__r/journal.tsv"
  # The request is still in flight (cloud-triage on it): nothing new. Once the label is gone, not
  # again within --route-hours; after that, a comment and the label on the same issue.
  unrouted 77 route-request cloud-triage
  : >"$FX/calls"
  run cyc
  [[ "$output" == *"route supply=0: request #77 still in flight"* ]]
  [ "$(calls 'issues -f title=')" -eq 0 ]
  [ "$(calls 'issues/77/')" -eq 0 ]
  jq '(.[] | select(.number == 77) | .labels) = [{name: "route-request"}]' "$FX/issues.json" >"$FX/i" && mv "$FX/i" "$FX/issues.json"
  run cyc
  [[ "$output" == *"route supply=0: last request at "* ]]
  [ "$(calls 'issues -f title=')" -eq 0 ]
  [ "$(calls 'issues/77/')" -eq 0 ]
  export ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 6 * 3600 + 60))
  run cyc
  grep -q '^gh api -X POST repos/o/r/issues/77/comments -f body=Traveling mode is short of routed work' "$FX/calls"
  grep -qxF 'gh api -X POST repos/o/r/issues/77/labels -f labels[]=cloud-triage' "$FX/calls"
  [ "$(calls 'issues -f title=')" -eq 0 ]
}

@test "route: an issue the owner excluded (route:parked, <state dir>/route-exclude) is never in a request" {
  unrouted 40 route:parked; unrouted 41 lint-parity p3; unrouted 42 P3; unrouted 44; unrouted 43 lint-parity
  mkdir -p "$T/store/o__r"
  printf '# the parked p3 backlog\np3\n' >"$T/store/o__r/route-exclude"
  run cyc --route-cap 5
  [ "$status" -eq 0 ]
  [[ "$output" == *"route-request issue #77 supply=0 batch=43,44"* ]]
  grep -q 'never route an issue carrying one): .*route:parked, main-red, route-request, .*, p3\.' "$FX/calls"
  # Everything excluded or routed: no request at all.
  unrouted 45 p3; jq 'map(select(.number != 44))' "$FX/issues.json" >"$FX/i" && mv "$FX/i" "$FX/issues.json"
  printf 'p3\nlint-parity\n' >"$T/store/o__r/route-exclude"; : >"$FX/calls"
  run cyc
  [[ "$output" == *"route supply=0: nothing unrouted to route"* ]]
  [ "$(calls 'issues -f title=')" -eq 0 ]
  [ "$(calls 'issues/77/')" -eq 0 ]
}

@test "route: --dry-run says what it would request and writes nothing" {
  unrouted 40
  run cyc --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"would file or label the route-request issue for 40"* ]]
  [ "$(grep -c '^gh ' "$FX/calls" 2>/dev/null || true)" = 0 ] || [ ! -f "$FX/calls" ]
}

@test "pin: enough dispatchable cloud-ready issues: no route request, and the pass is exactly as before" {
  # 25 cloud-ready, 10 dispatched at --busy 10: 15 left, fewer than 20; at --route-low 15, enough.
  ready_issues 1 25
  unrouted 40 lint-parity
  run cyc --route-low 15
  [ "$status" -eq 0 ]
  [ "$(calls 'labels[]=cloud-dispatch')" -eq 10 ]
  [ "$(grep -c '^gh ' "$FX/calls")" -eq 10 ]   # the ten dispatch labels, nothing else
  [[ "$output" != *"route"* ]]
  [[ "$output" == *"pass merged=0 reviews=0 repairs=0 dispatched=10 main=green" ]]
  # The default --route-low is twice --busy: 15 left is low then.
  : >"$FX/calls"
  run cyc
  [[ "$output" == *"route-request issue #77 supply=15 batch=40"* ]]
  # A candidate found blocked, or claimed by an open PR, is no supply; one past --busy is not
  # checked, so it counts. 40 cloud-ready at --busy 5: 1..5 blocked, 6..10 dispatched, 31..34
  # claimed: 26 left.
  rm -f "$FX/issues.json"; ready_issues 1 40; unrouted 41
  for n in 1 2 3 4 5; do touch "$FX/blocked-$n"; done
  jq -c '.[0].closingIssuesReferences = [{number: 31}, {number: 32}, {number: 33}, {number: 34}]' <<<'[{"number": 90, "headRefName": "work/90-x", "labels": [], "updatedAt": "2026-11-21T00:00:00Z", "body": "", "isDraft": false}]' >"$FX/prs.json"
  export ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 7 * 3600))
  : >"$FX/calls"
  run cyc --busy 5 --route-low 27
  [[ "$output" == *" dispatched=5 "* ]]
  [[ "$output" == *"route-request issue #77 supply=26 batch=41"* ]]
  [ "$(calls 'open-blockers.sh')" -eq 10 ]   # no blocker check past --busy
  : >"$FX/calls"; export ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 7 * 3600))
  run cyc --busy 5 --route-low 26
  [[ "$output" != *"route"* ]]
}

@test "cloud-dispatched: a merge before the latest dispatch is the last round's and keeps the label" {
  # PR 70 on work/60-auto merged at 23:00; 60 was dispatched again at 00:30 (journal), and its new
  # worker has no PR yet. 64 has no PR on its branch, but an open PR's body says "Part of #64".
  jq -n '[{number: 60, labels: [{name: "cloud-ready"}, {name: "cloud-dispatched"}], updatedAt: "2026-11-20T00:00:00Z"},
          {number: 64, labels: [{name: "cloud-ready"}, {name: "cloud-dispatched"}], updatedAt: "2026-11-20T00:00:00Z"}]' >"$FX/issues.json"
  echo '[{"number": 70, "merged_at": "2026-11-20T23:00:00Z"}]' >"$FX/closed-60.json"
  echo '[{"event": "labeled", "label": {"name": "cloud-dispatched"}, "created_at": "2026-11-20T20:00:00Z"}]' >"$FX/events-60.json"
  pr 71 "" work/other-branch $'Part of #64\n\nMore to do.'
  ORCHESTRATE_NOW=1795221000 "$SCRIPTS/travel-store.sh" journal --actor cloud-run:0 --action label --detail "item=60 label=cloud-dispatch" --store "$T/store" --repo o/r >/dev/null
  export ORCHESTRATE_NOW=1795222800   # 2026-11-21T01:00:00Z
  run cyc --stale-hours 100
  [ "$status" -eq 0 ]
  [ "$(calls 'issues/60/labels')" -eq 0 ]          # the merge predates the dispatch
  # Stale (idle 25h) still clears it when nothing refers to it; an open PR naming #64 keeps 64's.
  : >"$FX/calls"
  run cyc
  grep -qxF 'gh api -X DELETE repos/o/r/issues/60/labels/cloud-dispatched' "$FX/calls"
  [ "$(calls 'issues/64/labels')" -eq 0 ]
}

@test "a Dependabot PR is never labelled for repair: a conflict asks it to rebase once per head" {
  printf '97\tBLOCK\t%s\tCONFLICTING\t3\tconflict\n98\tBLOCK\t%s\tMERGEABLE\t2\tfail:build\n99\tBLOCK\t%s\tMERGEABLE\t3\tthreads=1\n' "${H40:0:9}" "${B40:0:9}" "${C40:0:9}" >"$FX/rows"
  pr 97 "" dependabot/npm/a; pr 98 "" dependabot/npm/b; pr 99 "" dependabot/npm/c
  run cyc
  [ "$status" -eq 0 ]
  [ "$(calls 'labels[]=cloud-repair')" -eq 0 ]
  grep -qxF 'gh api -X POST repos/o/r/issues/97/comments -f body=@dependabot rebase' "$FX/calls"
  [ "$(calls 'issues/98/')" -eq 0 ]                # a failing check waits for the host
  [ "$(calls 'issues/99/')" -eq 0 ]
  [ "$(calls 'review-ledger.sh repair')" -eq 0 ]
  # The same head two hours later: not asked again.
  : >"$FX/calls"; export ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 7200))
  run cyc
  [ "$(calls 'issues/97/comments')" -eq 0 ]
}

@test "an answered thread needs an App review newer than the answer before the PR merges" {
  # Ship at head H (01:00); then a reviewer's thread, answered by the author at 02:00 with no push.
  # pr-ready.sh --answered-threads shows the row READY with the answer's time in column 7.
  printf '5\tREADY\t%s\tMERGEABLE\t3\t-\tanswered:2026-11-21T02:00:00Z\n' "${H40:0:9}" >"$FX/rows"
  jq -n --arg s "$H40" '{head: {sha: $s}}' >"$FX/pull-5.json"
  app_status "$H40" success; app_status "${H40:0:9}" success
  printf 'x\t5\tship\t%s\t-\n' "$H40" >"$FX/ledger-5"
  pr 5
  run cyc
  [ "$status" -eq 0 ]
  [ "$(calls 'app-broker.sh merge')" -eq 0 ]
  grep -qxF 'gh api -X POST repos/o/r/issues/5/labels -f labels[]=cloud-review' "$FX/calls"
  [[ "$output" == *"pass merged=0 reviews=1 "* ]]
  # The review routine posts a newer success at the same head: now it merges, and asks no review.
  for s in "$H40" "${H40:0:9}"; do
    jq -n '[{context: "orchestrate/review", state: "success", creator: {login: "waaagh-bot[bot]"}, updated_at: "2026-11-21T03:00:00Z"}]' >"$FX/statuses-$s.json"
  done
  : >"$FX/calls"
  run cyc
  grep -qx "app-broker.sh merge --repo o/r --pr 5 --sha $H40" "$FX/calls"
  [ "$(calls 'labels[]=cloud-review')" -eq 0 ]
}

@test "a failure newer than the answer is a fix-first, not another review; an answer with no time asks none" {
  printf '5\tREADY\t%s\tMERGEABLE\t3\t-\tanswered:2026-11-21T02:00:00Z\n6\tSKIP\t%s\tMERGEABLE\t3\thold ready-but-skipped\tREADY answered:2026-11-21T02:00:00Z\n7\tREADY\t%s\tMERGEABLE\t3\t-\tanswered:?\n' \
    "${H40:0:9}" "${B40:0:9}" "${C40:0:9}" >"$FX/rows"
  printf '6\treview-ship\n' >"$FX/holds"
  for s in "${H40:0:9}" "${B40:0:9}"; do
    jq -n '[{context: "orchestrate/review", state: "failure", creator: {login: "waaagh-bot[bot]"}, updated_at: "2026-11-21T03:00:00Z"}]' >"$FX/statuses-$s.json"
  done
  jq -n --arg s "$C40" '{head: {sha: $s}}' >"$FX/pull-7.json"
  app_status "$C40" success; app_status "${C40:0:9}" success
  printf 'x\t7\tship\t%s\t-\n' "$C40" >"$FX/ledger-7"
  pr 5; pr 6; pr 7
  run cyc
  [ "$status" -eq 0 ]
  [ "$(calls 'labels[]=cloud-review')" -eq 0 ]
  grep -qxF 'gh api -X POST repos/o/r/issues/5/labels -f labels[]=cloud-repair' "$FX/calls"
  [ "$(calls 'app-broker.sh merge')" -eq 0 ]
}

@test "no threads repair while a review is running on the PR" {
  printf '90\tBLOCK\t%s\tMERGEABLE\t3\tthreads=1\n' "${H40:0:9}" >"$FX/rows"
  pr 90 cloud-review
  jq '.[0].updatedAt = "2026-11-20T23:50:00Z"' "$FX/prs.json" >"$FX/p" && mv "$FX/p" "$FX/prs.json"
  run cyc --stale-hours 999999
  [ "$status" -eq 0 ]
  [ "$(calls 'labels[]=cloud-repair')" -eq 0 ]
}

set_issue() { jq "(.[] | select(.number == $1)) |= ($2)" "$FX/issues.json" >"$FX/i" && mv "$FX/i" "$FX/issues.json"; }

@test "route: a request whose triage run failed is started again, with issues not asked for yet first" {
  for n in 40 41 42; do unrouted "$n"; done
  run cyc --route-cap 2
  [[ "$output" == *"route-request issue #77 supply=0 batch=40,41"* ]]
  unrouted 77 route-request cloud-triage   # the label never came off
  export ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 7 * 3600)); : >"$FX/calls"
  run cyc --route-cap 2
  [ "$status" -eq 0 ]
  [[ "$output" == *"route-request issue #77 supply=0 batch=42,40"* ]]
  del=$(grep -nF 'gh api -X DELETE repos/o/r/issues/77/labels/cloud-triage' "$FX/calls" | cut -d: -f1)
  add=$(grep -nF 'gh api -X POST repos/o/r/issues/77/labels -f labels[]=cloud-triage' "$FX/calls" | cut -d: -f1)
  [ "$del" -lt "$add" ]
  # Past --route-again-hours the first ones, still unrouted, are asked for again.
  set_issue 77 '.labels = [{name: "route-request"}]'
  export ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 73 * 3600))
  run cyc --route-cap 2
  [[ "$output" == *"batch=40,41"* ]]
}

@test "route: strangers' issues and claimed ones are never in a request" {
  for n in 40 41 42 43 44 45 46 47 48; do unrouted "$n"; done
  set_issue 48 '.author.login = "github-actions"'   # a user's login, not the App's
  pr 91 "" dependabot/npm/x 'Bumps x. <a href="u">#46</a>'   # an upstream number
  set_issue 40 '.author.login = "stranger"'
  set_issue 41 '.assignees = [{login: "me"}]'
  set_issue 42 '.labels = [{name: "hold"}]'
  set_issue 43 '.labels = [{name: "cloud-dispatched"}]'
  set_issue 44 'del(.author)'
  set_issue 47 '.author.login = "app/github-actions"'
  pr 90 "" work/90-x "Part of #45"
  run cyc
  [ "$status" -eq 0 ]
  [[ "$output" == *"route-request issue #77 supply=0 batch=46,47"* ]]
}

@test "route: a request GitHub refuses is not journaled, so the next pass asks again" {
  unrouted 40
  printf '#!/usr/bin/env bash\necho "gh $*" >>"$FX/calls"\nexit 1\n' >"$T/bin/gh"
  run cyc
  [ "$status" -eq 0 ]
  [[ "$output" == *"the request could not be posted"* ]]
  git -C "$T/store" pull -q --ff-only
  ! grep -q route-request "$T/store/o__r/journal.tsv"
}

@test "an answer the review finds inadequate gets one fix-first repair at the head its threads repair used" {
  pr 5
  printf '5\tBLOCK\t%s\tMERGEABLE\t3\tthreads=1\t-\n' "${H40:0:9}" >"$FX/rows"
  run cyc --stale-hours 999999
  [[ "$output" == *"repairs=1 "* ]]
  # The worker replied and pushed nothing; the review then judged the answer: failure.
  printf '5\tREADY\t%s\tMERGEABLE\t3\t-\tanswered:2026-11-21T02:00:00Z\n' "${H40:0:9}" >"$FX/rows"
  jq -n '[{context: "orchestrate/review", state: "failure", creator: {login: "waaagh-bot[bot]"}, updated_at: "2026-11-21T03:00:00Z"}]' >"$FX/statuses-${H40:0:9}.json"
  export ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 7200))
  run cyc --stale-hours 999999
  [[ "$output" == *"reviews=0 repairs=1 "* ]]
  export ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 7200))
  run cyc --stale-hours 999999
  [[ "$output" == *"reviews=0 repairs=0 "* ]]
  # Nor does a new thread at that head start another threads repair.
  printf '5\tBLOCK\t%s\tMERGEABLE\t3\tthreads=1\t-\n' "${H40:0:9}" >"$FX/rows"
  run cyc --stale-hours 999999
  [[ "$output" == *"repairs=0 "* ]]
}

@test "route: a request whose label GitHub refused is retried after --route-hours, not --route-again-hours" {
  for n in 40 41; do unrouted "$n"; done
  unrouted 77 route-request   # an open request, without the label
  # The comment posts; adding cloud-triage is refused.
  printf '#!/usr/bin/env bash\necho "gh $*" >>"$FX/calls"\ncase "$*" in *"issues/77/labels"*) exit 1 ;; esac\n' >"$T/bin/gh"
  run cyc
  [ "$status" -eq 0 ]
  [[ "$output" == *"cloud-triage could not be added to #77"* ]]
  [[ "$output" == *"route-request issue #77 supply=0 batch=40,41"* ]]
  # Within --route-hours: nothing new. Past it, well inside --route-again-hours: asked again.
  export ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 7 * 3600)); : >"$FX/calls"
  run cyc
  [ "$status" -eq 0 ]
  [[ "$output" == *"route-request issue #77 supply=0 batch=40,41"* ]]
  [ "$(calls 'issues/77/comments')" -eq 1 ]
}

@test "route: a request whose label was added still waits --route-again-hours for the same batch" {
  for n in 40 41; do unrouted "$n"; done
  unrouted 77 route-request
  run cyc
  [[ "$output" == *"route-request issue #77 supply=0 batch=40,41"* ]]
  export ORCHESTRATE_NOW=$((ORCHESTRATE_NOW + 7 * 3600)); : >"$FX/calls"
  run cyc
  [[ "$output" != *"batch=40,41"* ]]
  [[ "$output" == *"nothing unrouted to route"* ]]
}
