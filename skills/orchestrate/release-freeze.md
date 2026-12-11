# Releases without a freeze

Merging to the default branch never stops, a release included (`forward-fix.md`). A release that
verifies a commit and then promotes it does not need main to stand still: it needs a fixed SHA.
The old freeze (#208: hold every PR on every merge path and disarm every armed auto-merge while a
release ran) is retired.

## Steps

1. **Pick the SHA.** The newest default-branch SHA whose full post-merge suite is verified green:
   `"$SCRIPTS/main-health.sh" --repo OWNER/REPO` printing `green <sha> ...` with no `mixed-heads`
   names it. With `mixed-heads`, or while main is red, walk back to the newest SHA at which every
   post-merge workflow has a completed green run (`forward-fix.md`, "Releases").
2. **Release from that SHA**, never from the moving tip: tag it (`git tag <version> <sha>`) or
   dispatch the release workflow with that ref. Every check of the release run reads that SHA.
3. **Keep merging.** PRs merge on their own green checks the whole time. If no recent SHA is
   verified green, the release waits for the `main-red` fix lane; merging still does not.

## `freeze.sh` now

- `freeze.sh start` is refused (exit 4) and writes nothing.
- A freeze an older copy started (`<state dir>/FREEZE`) still holds every PR on every merge path
  until it is lifted: `freeze.sh status` shows it and the auto-merges it disarmed, `sweep` disarms
  any armed since, and `freeze.sh end` re-arms each recorded PR that is still open with its own
  merge method, then removes `FREEZE`. Lift it as soon as it is found.

## When GitHub refuses (exit 6)

GitHub has no REST call that disables or enables auto-merge: both are GraphQL mutations, and
Claude Code cloud sessions are refused GraphQL (HTTP 403, #108). The auto-merge *state* is read
over REST (`auto_merge` on `GET repos/O/R/pulls/N`). On exit 6 the output names the PRs still
armed (or not re-armed) and the owner action:

- disarm or re-arm them with the GitHub MCP tools (`disable_pr_auto_merge`,
  `enable_pr_auto_merge` with the recorded method), or from a local session; then
- run the same `freeze.sh` command again: it reads each PR back over REST and finds the work done.

`end` keeps the freeze while any recorded PR is not re-armed. `end --no-rearm` lifts it anyway and
prints the PRs left for the owner to re-arm. A re-arm runs as this session's account; the record
keeps the original login so the report can say whose PR was touched.
