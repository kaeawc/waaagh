# Failure triage: rerun first, reproduce second

A reproduction lane is the most expensive answer to a red check. Measured once: a PR that changed
only a Gradle TOML file failed its TypeScript lint ratchet with "oxlint did not emit parseable
JSON". A worklane reproduced lint on the PR head and on main in fresh worktrees (about 80k tokens
and 8.5 minutes); both passed. The rerun afterwards cost nothing and passed too.

## The rule (repair role, PR doctor, anyone triaging a PR's red check)

1. Classify first with the repository's classifier (for example its `classify-failure.sh`) and
   known-flakes list, reading one job log with `job-log.sh`.
2. Ask `"$SCRIPTS/failure-triage.sh" decide --pr N --head SHA --check NAME --verdict <first word
   of the classifier's verdict> --log <saved job log>`. It prints one action:
   - `rerun-full` — the log shows a needs dependency that did not succeed (below): re-run the
     whole run with `rerun --full`, whatever the verdict.
   - `rerun` — re-run the failed jobs once: the verdict is a known flake or infra; the log
     matches a recorded signature; or the verdict is unknown and the check's domain does not
     intersect the PR's changed paths (TS lint on a TOML-only diff).
   - `reproduce` — the same check already failed, was re-run on this same head, and failed again.
     Only now spend a reproduction lane (or fix it if the cause is plain from the log).
   - `triage` — ordinary triage: the classifier placed it, the domain intersects the diff, or no
     domain is configured for the check. Read the log; fix it if the diff caused it.
3. Re-run with `"$SCRIPTS/failure-triage.sh" rerun --pr N --head SHA --check NAME --run ID`. It
   checks the head has not moved and refuses a second rerun of that check on that head (exit 3),
   so "rerun until green" cannot happen. Wait for the rerun's result before anything else.
4. **Record the signature** once a cause is known (after a rerun passes, or after the reproduction
   explains it): `"$SCRIPTS/failure-triage.sh" record --check '<check glob>' --pattern '<ERE that
   matches the log line>' --note '<what it is>' --source 'PR N run ID'`. The next occurrence is
   then `rerun known-signature`. If the repository has its own classifier with a known-flakes
   list, also add the signature there in a PR, so CI and other sessions classify it too.

## A needs dependency that did not succeed: rerun in full

Measured once: two PRs failed a gate job whose first step checks `needs.<detect>.result ==
success`. The detect job was `abandoned` (no runner picked it up). `gh run rerun --failed` re-ran
only the gate job, which read the same `abandoned` result and failed again: a CI cycle lost.

- `decide --log` recognises this before any verdict: a log line naming `needs.<job>.result` with
  `abandoned`, `cancelled` or `skipped` (a `!=` comparison is not one), or a recorded signature
  whose note starts `needs-dependency` (record the repository's own wording, e.g. `test abandoned
  = success`, that way). It prints `rerun-full needs-not-success needs=<job> result=<result>`,
  even after a failed-jobs rerun on the same head.
- Re-run with `failure-triage.sh rerun ... --run ID --full`: `gh run rerun ID` without
  `--failed`, so the dependency runs again. Once per PR, head and check.
- On the default branch there is no PR: `triage-tick.sh rerun` reads the run's failed-job log
  through `failure-triage.sh needs` and re-runs the whole run on a hit, once per head SHA
  (`--needs-only` for a run the classifier did not call a flake; roles/triage-tick.md).
- Still not successful after the full rerun: `decide` prints `triage runner-pool`. That is not the
  code; do not reproduce it.
- **Runner pool.** Each hit is logged to `needs-hits.tsv`. When two or more PRs hit it within the
  hour, `decide` adds `pool=suspect prs=<N,...>` and `failure-triage.sh pool` prints
  `runner-pool suspect`. Look at the runner pool before re-running anything else: a repository or
  organization variable that disables runners, a `runs-on` label switched between hosted and
  self-hosted on the base branch, self-hosted runners offline (`gh api repos/O/R/actions/runners`),
  or a hosted-runner outage on githubstatus. Report it once for all the PRs, not once per PR.

## A package mirror outage: one outage, one fix

Measured once: an Ubuntu apt mirror stalled for over an hour. Two required checks ran a plain
`apt-get update && apt-get install`, so main and 15 open PRs went red together and the merge queue
stopped. The one job with a bounded install helper and fallback mirror was classified rerun; the
plain-apt steps had no signature, came back "unknown", and every rerun failed the same way.

- `decide --log` recognises a failed package fetch (`failure-triage.sh mirror`: apt `Failed to fetch`,
  `Temporary failure resolving`, `Unable to connect to ...ubuntu.com`, `Hash Sum mismatch`, `Could not
  get lock`; pip, npm and Maven/Gradle network errors) before any verdict. It prints `rerun
  mirror-outage mirror=<kind>` once; a second failure on the same head prints `triage
  mirror-outage-persists`: the install path is the fix, not the PR's code. Each hit is logged to
  `mirror-hits.tsv`.
- `failure-triage.sh outage` prints `mirror-outage suspect prs=<N,...>` when two or more PRs hit it
  within the hour, and `decide` adds `pool=suspect prs=...`. Report it as one line, hold the
  per-PR reruns, fix the install path once (one PR), then rerun the failed PRs in a batch.
- **Required checks must not depend on a live public mirror.** Prefer, in order: a tool preinstalled
  on the runner image; a pinned release download with a checksum (and a cache); or one shared,
  bounded install helper (retries, timeouts, a fallback mirror) that every job calls instead of
  plain `apt-get`. A plain `apt-get update && apt-get install` in a required check is a defect to
  fix once the outage is over.
- waaagh's own `test.yml` follows this: bats comes from a pinned, commit-checked clone, and
  shellcheck and jq are on the runner image; nothing in it apt-installs.

A pass after a rerun does not make a check healthy forever: a check that needs reruns on more than
one PR is a flaky gate, worth an issue. A green that came only from a rerun still counts as a
rerun under Main health in `SKILL.md`.

## A single test timeout under host load: infra, retried once

A single test timeout while host load was above the admit limit is infra: a 30 s per-test timeout
fires when 1-minute load is far over the core count, and the test is not at fault. `gate-slot.sh
--retry-on-timeout 1 -- CMD` handles it: when CMD exits 124 (or, with `--timeout-pattern REGEX`,
prints a matching line in its last 20 lines) and `host-load.sh` holds on the 1-minute load at that
moment, it releases every slot, waits (`--retry-wait`, default 300 s) for `host-load.sh --lag-admit`
to say ADMIT, takes the slots again and runs CMD once more, logging each step. A second timeout, a
timeout on a calm host, a load that never drops and any other failure end with CMD's own exit
status and are triaged as above (#445).

## A git network op timed out: look for an auth prompt or an agent approval first

A `git fetch`, `push` or `ls-remote` that hangs is usually waiting for a person, not a slow network:
an ssh passphrase, a host-key question, or an ssh agent asking for an approval (a 1Password
`IdentityAgent` certificate-signing prompt). Do not retry it as it is. The scripts run git through
`orch_git_net` (`_lib.sh`):
- ssh prompts are refused (`GIT_TERMINAL_PROMPT=0`, ssh `-o BatchMode=yes` when neither
  `GIT_SSH_COMMAND` nor `GIT_SSH` is set; a set one is used as given) and the reason follows git's
  stderr as `orch_git_net: prompt-refused: <line>`;
- BatchMode does not stop an agent's approval prompt, so every call also has a time limit,
  `ORCHESTRATE_GIT_NET_TIMEOUT` seconds (default 90, 0 = none), ending with exit 124 and
  `orch_git_net: timed-out after Ns: an ssh agent or credential helper may be waiting for an approval`.
  A push that runs a pre-push hook gets `ORCHESTRATE_GIT_NET_HOOK_TIMEOUT` instead (default 1800 s, 0 = none) unless that variable is set.

Approve or unlock the agent, fix the credential, or point the repo at HTTPS in
`<state dir>/git-net.env`. That file is data, never sourced: `KEY=value` lines (blank lines and `#`
comments skipped, one pair of surrounding quotes dropped, no expansion) of `GIT_CONFIG_KEY_<n>` and
`GIT_CONFIG_VALUE_<n>` pairs whose key is `url.<base>.insteadOf` or `url.<base>.pushInsteadOf`; any
other line or key is warned about and ignored, so the file cannot run a command (it may come from a
state store other machines write to). To change the ssh command, set `GIT_SSH_COMMAND` in the
caller's environment instead. An HTTPS override: `GIT_CONFIG_COUNT=1`,
`GIT_CONFIG_KEY_0=url.https://github.com/.insteadOf`, `GIT_CONFIG_VALUE_0=git@github.com:`. A bare
`git` command run by hand has no such guard: set `GIT_TERMINAL_PROMPT=0` and
`GIT_SSH_COMMAND='ssh -o BatchMode=yes'`, and bound it with a timeout (#442).

## Check domains

`<state dir>/check-domains` maps check names to the paths they are about, one line per check:

```
# <check name glob> => <path patterns>
lint* => *.ts *.tsx *.js package.json pnpm-lock.yaml .oxlintrc.json
android* => android/ gradle/ *.gradle.kts
```

Include the check's own config, lockfiles and workflow file in its domain: a change to those can
break it. The first matching line wins; a pattern ending in `/` is a directory prefix, any other is
a glob where `*` also matches `/`. A check with no line is never assumed disjoint.

## Briefing cloud sessions

A cloud session cannot ask; whatever it needs to know about its container must be in the brief.

- **Container knobs up front.** Cloud containers are small (often 4 cores). Put the repository's
  container settings in the gates text or `<state dir>/cloud-brief.md`: a longer local test wall
  timeout, fewer test workers, which suites to skip locally and leave to CI. Without them, a
  session spends its time on local timeouts that are not failures.
- **Never kill by pattern.** No `pkill`, `pkill -f`, `killall` or `kill $(pgrep ...)`: a pattern
  matches the session's own shell or tool runner. One session ran `pkill -f prepush` and killed
  its own shell, losing about 10 minutes. Kill only a PID the session started and recorded
  (`SKILL.md`: never kill what you did not start).
