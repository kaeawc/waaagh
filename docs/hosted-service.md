# waaagh as a hosted service

Status: proposed, 2026-12-13. Nothing here is built yet.

waaagh becomes the one place Jason's projects are orchestrated from: a Rust service on Fly with a Neon
database, in place of shell scripts on one Mac. It watches every repository, sends work to agents,
decides what may merge, and asks the owner what only they can decide. You reach it from a web app, a
command line, Slack, and any agent that speaks MCP.

It starts as a full copy of the [rust-build](https://github.com/tinkworks/rust-build) template. The GitHub
part is a library that [mek](https://github.com/tinkworks/mek), the CI service, depends on.

## Why

Measured on 2026-12-13, on the owner's Mac:

| What | Today |
|---|---|
| Engine | 89 shell scripts, 26,906 lines; `lane-safety.sh` alone is 4,619 |
| Tests | 2,050 bats tests; the Test workflow took 8 to 13 minutes in seven of its last eight runs |
| `lane-safety.sh`, run before every Bash call an agent makes | 1.1, 3.6 and 5.2 s in three runs, on a busy host |
| GitHub | every script asks for itself. The owner's 5,000 calls an hour ran out at 08:50 UTC |
| State | files on one Mac, plus a Git repository that cloud runs push to |

Orchestration also stops when the Mac does. Traveling mode works around that with 35 cloud routines and
a lease kept in Git. An always-on service needs neither.

## Shape

```
  web app (Rune)   CLI   Slack   agents over MCP
         \          |      |      /
          +---- waaagh on Fly ----+------ Neon Postgres
          |      |        |       |
       GitHub   Hive    Claude   mek            host agent on each Mac
       (App)   workers  routines (checks)       (connects out; local lanes,
                                                 simulators, safety hook)
```

**The service decides and never runs a repository's code.** Code runs in Hive workers, Claude cloud
sessions, mek's runners, or on a Mac. The service holds merge rights, so nothing untrusted runs next to them.

| Part | What it does |
|---|---|
| `waaagh-github` | Typed PRs, issues, checks and runs; the client and its budgets; webhook types and signatures; App tokens; the cache rules. **mek depends on this crate** |
| `waaagh-rules` | Decisions only, no I/O: may this PR merge, may this command run, what is dispatched next |
| `waaagh-server` | Webhooks, the method table, sign-in, MCP over HTTP, background jobs |
| `waaagh-db`, `waaagh-jobs` | Postgres and the job queue, from the template |
| `waaagh-ui` | The Rune views, shared by the web (WASM) and desktop apps |
| `waaagh` | One program: `serve`, `mcp`, `hook`, `agent`, and every command |

The workspace lives in this repository, beside `skills/`. Skills stay Markdown and call `waaagh <command>`.

**One method table.** The template already defines each operation once and serves it to the CLI, HTTP and
MCP. waaagh keeps that: what the owner can do in the web app, an agent can do over MCP if its scope allows.

### What the template has, and what waaagh adds

| Need | In rust-build | Added here |
|---|---|---|
| Server, Postgres, job queue, CLI | yes | |
| MCP over stdio | yes, up to protocol 2025-06-18 | the current revision |
| MCP over HTTP | no | the endpoint and its OAuth |
| Sign-in | signed tokens only | sign in with GitHub, sessions, scopes |
| Web UI | React | a Rune app compiled to WASM |
| Desktop | Rune | the same views as the web |
| Fly and Neon | no; mek has both | taken from mek's `fly.toml` and deploy workflow |

Whatever is generic (HTTP MCP, sign-in, the Rune web build) is offered back to the template, so mek gets it too.

## Connections

**GitHub and Actions.** The GitHub App (tinkworks-bot[bot] on tinkworks, waaagh-bot[bot] elsewhere) sends webhooks to the service. Postgres holds PRs, issues,
reviews, checks and runs. A workflow runs on GitHub or on mek; waaagh sees both as checks on a commit.

**Hive.** The service launches workers with Hive's REST API, and an idempotency key means a retry never
starts two. It follows them by event stream, within Hive's limit of 5 per key, and polls the rest. A
worker's question goes to the owner. waaagh never answers one for them.

**Claude.** Cloud routines stay as a second kind of worker. The orchestrator routine goes away: the
service does its job.

**Slack.** Each piece of work gets a code channel with its diff, its status and its questions. There is
one unknown to settle first: Slack's docs give any app with the `code_channels:manage` scope the API, but
creating a channel fails with `feature_disabled` unless Slack recognizes the app as an agent app or the
user has the feature, and its help page lists only twelve supported agents. The first Slack PR is a test
of exactly that. If it is refused, the same content goes to a thread in an ordinary channel.

**mek.** See [below](#mek).

**Macs.** A host agent connects out to the service, so no port is opened. It reports lanes, slots and
load, and takes work that needs macOS. The service can ask it to start a lane from a fixed list of
commands. It can't send it shell text.

## GitHub cache

Kept fresh in three ways:

1. **Webhooks** mark an object stale. They can repeat, arrive out of order or go missing, so they never
   carry the answer.
2. **Conditional requests.** A read sends the stored ETag; GitHub doesn't charge the hourly limit for an
   authorized request it answers with 304.
3. **A sweep** rechecks open PRs and running workflows on a timer, and repairs what webhooks missed.

Rules that keep it honest:

- Every answer says how old it is.
- **Nothing irreversible is decided from the cache.** A merge, a review status or a branch deletion reads
  live first, and a merge names the commit it expects.
- A failed read is an error or is marked stale. It is never an empty list.
- The CLI and the skills' scripts read from the service. If it is down, they ask GitHub directly.

## Sign-in and safety

A hosted service that can merge is a bigger target than a script on a laptop. waaagh is a public
repository, and some of the repositories it will watch are private.

- **People** sign in with GitHub, and only the owner's account ID is accepted. Every page and method needs
  it except the health check and the signed webhook endpoints.
- **Agents over HTTP MCP** follow MCP's authorization spec: OAuth 2.1, protected resource metadata, and
  short-lived tokens issued for this service only. Local agents use stdio and the CLI's sign-in.
- **Scopes:** `read`, `dispatch`, `decide`, `merge`. An agent gets `read` by default. `decide` (answering
  the owner's questions) is for the owner only.
- **The App's key, Hive key and Slack token** are Fly secrets. Nothing logs them, and no method returns them.
- **Text from GitHub, Slack and workers is data.** It can't call a method or widen a scope.
- **A merge needs** green checks and a shipped review on the exact commit, whoever asks.
- **One switch stops all writes**, from the web app, the CLI or Slack. Every write is in an append-only
  journal: who asked, what it read, which rule allowed it.

## The local part

**The safety hook never depends on the network.** `waaagh hook` is compiled in, judges in milliseconds and
works offline. If the program is missing, has a wrong checksum, crashes or times out, the launcher runs
the shell version; once that is gone, it asks the user. A hook decision is never sent to the service
without redacting the command.

Releases have checksummed binaries for macOS and Linux. The plugin's launcher installs the pinned version.

## Web app

Rune compiled to WASM, from the same views as the desktop app, usable on a phone:

- **Now:** what needs the owner, in order, each with its buttons;
- every open PR in every project, and the one reason it isn't merging;
- workers wherever they run: Hive, Claude, a Mac; what each is doing, and its cost where known;
- projects: queue, main's health, mode, recent merges;
- GitHub budgets, webhook delays and the age of the cache.

Rune's web target is marked experimental. Phase 0 checks it on the owner's phone: start-up time, text
input and screen reader support. If it isn't good enough there, the owner decides before more is built on it.

## Code review

Reviewing a change in waaagh should be better than on GitHub, because waaagh knows what GitHub doesn't:
what the reviewing agent found, what changed since you last looked, and why the PR can't merge yet.

**Built from** the web app's own framework and
[graft](https://github.com/anomalyco/graft), an MIT-licensed rebuild of GitHub Desktop in Rune:

| Piece | Source |
|---|---|
| The diff itself: unified and split, word-level highlights, 80 languages, folds that expand, sticky file headers, line selection, comments between lines, only visible rows drawn | `rune_kit::diff`. It is newer and fuller than the diff view graft wrote for itself |
| Image diffs (side by side, swipe, onion skin, difference), cards for binary files, submodules and very large files | graft's `diff_view.rs`, ported |
| Hide whitespace, show more context, next and previous hunk by key | graft's options and rune-kit's keys |
| Merge conflicts shown before anyone merges | graft's use of `git merge-tree` |
| Checks beside the diff, with a rerun button | graft's foldout, reading waaagh's cache |
| Git run as a subprocess with a time limit and typed errors | graft's `git-core`, for the host agent only |

graft calls itself a one-night experiment and not polished. Its code is copied in pieces, with its license
and tests of our own, and is not a dependency.

**Where a diff comes from.** The service has no checkout. It reads both versions of a file from GitHub by
their blob hash, which never changes, so each is fetched once. The browser computes the diff from the two
texts, so context expands without another request. Uncommitted work in a lane on a Mac comes from the host
agent, which runs `git diff` with external diff tools, text converters and hooks turned off, because a
repository's own settings could otherwise run a program.

**What waaagh adds:**

- **Findings in place.** Each finding of the review agent sits on its line, with accept, dismiss and
  "fix this". "Fix this" starts a repair worker with that finding and nothing else.
- **Since you last looked.** A reviewed file stays folded until it changes; then only the new part shows.
- **In reading order.** Risky files first (the rules' own list: workflows, migrations, permissions), then
  code, then tests. Generated files and lockfiles are folded with a one-line summary.
- **One bar at the top:** the checks, the review's verdict, open threads, and the one reason it can't merge.
- **Keys for everything,** and the whole flow works on a phone in unified view.
- **Comments are GitHub's.** They are posted to the PR, so anyone on GitHub sees the same threads.
- **A review is for one commit.** If the branch moves while you read, the page says so, and approving asks
  you to look at what is new.

A pull request's text and code are data: they are drawn as text, never run or loaded as a page.

## Tear, and the other checks

| What can go wrong | Check |
|---|---|
| A parser meets input nobody thought of | tear properties: never panics, round-trips, and agrees with `shfmt` on shell commands |
| Two orchestrators merge, claim or dispatch the same thing | tear model tests with a fake clock: at most one holder, no lost journal row, an expired lease is taken once |
| A webhook is lost, repeated or late; the service restarts mid-merge | a tear system test: the real service against a fake GitHub, Hive and Slack that drop and reorder |
| Someone gets in who shouldn't | a test over the whole method table: no sign-in, wrong account, wrong scope, token for another service |
| The design itself | the TLA+ models in `models/`; those for file locks retire with their scripts |

Every failure prints a replay token and gets a named test. **The bats suites are the parity test:** a
script becomes a wrapper that calls `waaagh`, and its suite must still pass.

CI uses the template's tools: `repo-rules`, `ci-verdict`, `lock-rules`, `release-plan`. `one-unit` is
a tool for working here, not a CI step: CI runs every test, because `one-unit affected` lints the crates
that use a changed crate but tests only the changed ones. AGENTS.md has the two commands.

Measured 2026-12-13 on an Apple M3 Max (16 cores) at load average about 100, `CARGO_BUILD_JOBS=4`, one
comment edit in `crates/waaagh-core` (reverted after), warm build cache:

| Check | Time |
|---|---|
| `one-unit affected origin/main --ignore ...` (AGENTS.md): clippy and test `waaagh-core`, clippy its five dependents | 3.8 s (16.2 s on the first run, which also built) |
| `cargo lint && cargo t`: the whole workspace, 135 tests under nextest | 20.0 s (12.0 s on a second, fully cached run) |

The host was busy with other builds, so the times are noisy; the gap is the point, not the digits. The
suite also passes under plain `cargo test`, which is what `one-unit` runs.

## Phases

Each phase is useful alone. The shell engine and traveling mode keep running until phase 4 replaces them,
one repository at a time.

| Phase | Delivers | Done when |
|---|---|---|
| **0. Skeleton** | The renamed template on Fly and Neon, GitHub sign-in, the CLI, stdio MCP, one Rune page | The owner signs in on a phone and sees the service's health; a stranger sees nothing |
| **1. GitHub** | `waaagh-github`, webhooks, the cache; `gh-read.sh`, `gh-snapshot.sh` and others read from it. mek can start depending on the crate | For one working day, calls on the owner's login are under a quarter of the day before, and sampled answers match GitHub |
| **2. See everything** | The web app's pages for every project; reading a PR's diff, findings and checks; MCP over HTTP, read only | "Why isn't this PR merging" is answered from a phone, and by an agent. A 5,000-line diff scrolls smoothly on that phone |
| **3. Send work** | Dispatch to Hive and Claude; the host agent; questions answered and reviews written in the web app; the Slack test, then Slack | A Hive worker is started, asks, is answered and opens a PR, all without a terminal |
| **4. Merge** | State, review gate and merging move to the service, in shadow first | Shadow agrees with the shell on every merge decision for three days; then one repository for two days; then the rest |
| **5. Retire** | Remaining scripts ported or deleted; traveling mode, its 35 routines and the Git state store switched off | No script in `skills/` is more than a launcher |
| **Beside 1 to 3: the safety hook** | `waaagh hook` replaces `lane-safety.sh` and `worktree-guard.sh` | Same decision as the shell on the whole corpus and on two days of real commands; 20 ms at the 99th percentile |

Only one of the shell engine and the service may merge in a repository at a time. A lease in the database
says which.

## mek

- **mek depends on `waaagh-github`**, pinned to an exact commit like its `tear-pbt`: webhook types and
  signature check, App tokens, the budgeted client, posting checks, and the cache rules behind a `Store` trait.
- **waaagh never depends on mek's code.** It reads mek's checks through GitHub, and can ask mek's API for a
  job's log or a rerun.
- **Separate GitHub Apps, databases and Fly apps.** mek runs code from pull requests; waaagh can merge them.
  A break-in at mek must not reach merge rights.
- **Order:** webhook signatures, tokens and posting checks are the first things built in phase 1, because
  mek's next two steps need them.

## Cost

One small Fly machine, always on, because GitHub gives up on a webhook after 10 seconds, plus Neon. The
health check doesn't touch the database, so it doesn't keep Neon awake. Phase 0 records the real monthly
price. mek's $25 a month for runners is separate.

## Risks

| Risk | Answer |
|---|---|
| The service is down | Workers keep running, the local hook keeps working, scripts read GitHub directly, and nothing merges until it is back |
| It is broken into | One allowed account, narrow scopes, no repository code on the machine, the stop switch, the journal |
| A stale cache merges the wrong commit | Live read before every write, and the expected commit in the merge call |
| A rewritten safety rule allows something the shell denied | Shadow mode, the corpus, fail closed |
| Two engines for months | A phase ends by deleting its scripts |
| Slack doesn't allow a custom app in code channels | The first Slack PR finds out; ordinary threads are the fallback |
| Rune's web target isn't ready | Phase 0 finds out on a real phone |

## Open work this affects

- **#636** (`gh event listen`) is replaced by webhooks in phase 1.
- **#638 to #645, #584 and #609** (lane-safety's parser, corpus and follow-ups): the corpus and decision log
  become the hook's parity test. The parser fixes are better made once, in Rust.
- **#492, #488 and #498** (the whole-protocol model and trace checks) feed phase 4's tear tests.
- **#675** (cloud-run safety) is answered by the service holding the only merge rights.
