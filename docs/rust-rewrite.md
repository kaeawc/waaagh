# Rewriting waaagh in Rust

Status: proposed, 2026-12-13. Nothing here is built yet.

waaagh's engine moves from shell scripts to one Rust program, `waaagh`. It keeps GitHub's pull
requests, issues and Actions runs in a local cache, serves its own dashboard, and exposes the
GitHub part as a library that [mek](https://github.com/kaeawc/mek) depends on. The skills stay
Markdown: they call `waaagh <command>` instead of a script.

## Why

Measured on 2026-12-13 on the owner's Mac, at `origin/main` unless it says otherwise:

| What | Today |
|---|---|
| Engine | 89 shell scripts, 26,906 lines; `lane-safety.sh` alone is 4,619 |
| Tests | 2,050 bats tests, 39,375 lines; the Test workflow took 8 to 13 minutes in seven of its last eight runs (the eighth failed early) |
| `lane-safety.sh`, run before every Bash call an agent makes | 1.1, 3.6 and 5.2 s in three runs, on a busy host |
| GitHub | every script asks for itself. The owner's 5,000 calls an hour ran out at 08:50 UTC |
| Locks | nine scripts take file locks, and `models/` holds nine TLA+ models of them |

Three kinds of bug keep coming back, and all three come from the shell: text parsed twice and
differently (#641, #644, #645), locks and leases built from files (#616, #626, #681), and two
readers of GitHub that disagree (the GraphQL and REST routes, #683).

## Shape

```
        GitHub  <--- one client, one budget --->  waaagh-github (library)
                                                   |            |
                                        waaagh (this repo)     mek (hosted)
                                        SQLite, on the host    Postgres on Neon
                                        CLI, hooks, dashboard  webhooks, checks, runners
```

| Crate | What it holds | I/O |
|---|---|---|
| `waaagh-github` | Typed PRs, issues, reviews, checks and runs; the client; the cache rules; a `Store` trait. **The crate mek depends on** | through traits |
| `waaagh-rules` | Decisions only: may this PR merge, what does this review cover, may this command run, what is dispatched next | none |
| `waaagh-state` | Ledger, holds, claims, slots, leases and journal, in one SQLite file per host | SQLite |
| `waaagh` | The program: commands, hooks, the daemon and the dashboard | all of it |

The workspace starts as a copy of the rust-build template, cut down with its `new-tool` skill. It
lives in this repository, beside `skills/`, so a skill and the command it calls change in one PR.

## GitHub cache

One process on the host, `waaagh serve`, owns every read. Commands ask it over a local socket. With
no daemon running, a command opens the same SQLite file and does the read itself.

**Kept fresh in three ways, cheapest first:**

1. **Events.** A webhook delivered to mek, or `gh event listen` (#636) until mek has webhooks, marks
   an object stale. Events are hints: they can repeat or go missing, so they never carry the answer.
2. **Conditional requests.** A REST read sends the stored ETag. GitHub doesn't charge the hourly
   limit for an authorized request it answers with 304.
3. **A sweep.** Every open PR and running workflow is rechecked on a timer, which repairs whatever
   the events missed.

**Rules that keep it honest:**

- Every answer says how old it is. A caller states what it accepts: `--max-age 60s`, or `--live`.
- **Nothing irreversible is decided from the cache.** A merge, a review status, a label that starts a
  worker and a branch deletion read live first, and a merge names the commit it expects.
- A failed read is an error or an answer marked stale. It is never an empty list.
- A finished run, a merged PR and a commit's files don't change, so they are fetched once.
- Reads use the waaagh-bot installation's own 5,000 an hour, then the owner's. Repositories the App
  can't read, and answers that depend on who asks, go straight to the owner's login, as in the `gh`
  shim of 2026-12-13.

## Dashboard

`waaagh serve` shows, at `127.0.0.1`:

- every open PR: checks, review verdict, holds, and the one reason it is not merging;
- lanes, claims, slots and device locks, with their age;
- decisions waiting for the owner;
- traveling mode: mode, lease, guard and the last pass of each repository;
- both GitHub budgets, and which command spent them;
- the age of the cache.

It starts read-only and listens only on this host. It checks the `Host` header, so a web page can't
read it through DNS rebinding. Private repositories' data stays in the local store. A hosted copy in
mek comes later, behind a sign-in.

## Tear, and the other checks

| What can go wrong | Check |
|---|---|
| A parser meets input nobody thought of (shell commands, PR bodies, API replies) | tear properties: never panics, round-trips, and agrees with `shfmt`'s parse of the same command |
| Two orchestrators merge, claim or dispatch the same thing | tear model tests of `waaagh-state` with a fake clock: at most one holder, no lost journal row, an expired lease is taken once |
| An event is lost, repeated or late | a tear system test: the real daemon and two real orchestrators against a fake GitHub that drops and reorders events. The cache ends up right, and no merge uses an old head |
| The lease design itself | the TLA+ models already in `models/`. SQLite transactions replace the file locks, so most of those models retire with their scripts |

Every failure prints a replay token, and the bug gets a named test. Time comes from a fake clock, so
no test sleeps.

**The bats suites are the parity test.** When a command is ready, its script becomes a wrapper that
calls `waaagh`, and the script's existing suite must pass against it unchanged. Skills, cloud routines
and other repositories' wrappers keep working, because the script's name and exit codes stay. Suites
that replace a sibling script with a stub need a port of the stub; they are counted before each phase.

## rust-build's tools

| Tool | Use here |
|---|---|
| `one-unit` | an agent runs one test or lints one crate |
| `repo-rules` | the written rules that `docs.bats` checks today |
| `ci-verdict` | which jobs a PR needs: a docs change doesn't run the engine's tests |
| `lock-rules` | what a PR did to `Cargo.lock` |
| `release-plan` | what a tag would release |

## Getting the program onto a machine

A hook runs before every command, so the program has to be there already. Each release has binaries for
macOS and Linux (musl), with checksums pinned in this repository. The plugin's launcher downloads the
pinned version once and checks it. Cloud environments install it in their setup step.

**The safety hook keeps failing closed.** If the program is missing, has the wrong checksum, crashes
or times out, the launcher runs the shell version. Once that is deleted, it asks the user, as
`lane-safety-hook.sh` does today.

## Phases

Each phase is several PRs, is useful alone, and can be turned off with one setting that puts the script
back. Traveling mode keeps running throughout.

| Phase | Delivers | Done when |
|---|---|---|
| **0. Workspace** | The crates, CI with the five tools, release binaries, the launcher | `waaagh --version` runs from the plugin on macOS and in a cloud session |
| **1. GitHub cache** | `waaagh-github`, the store, `waaagh serve`, `waaagh gh` for reads. `gh-read.sh`, `gh-rest-pr.sh`, `gh-snapshot.sh` and `gh-budget.sh` become wrappers | For one working day, hourly calls on both budgets are under a quarter of the day before, and a sampled comparison with live reads finds no wrong answer |
| **2. Safety hook** | `lane-safety` and `worktree-guard` in `waaagh-rules` | Same decision as the shell on the whole test corpus and on two days of real commands in shadow mode; 20 ms at the 99th percentile |
| **3. Dashboard** | The pages above | The owner can answer "why isn't this PR merging" without a terminal |
| **4. State and merging** | Ledger, holds, claims, slots, review gate, `pr-ready`, `pr-merge`, merge queue | The tear model and system tests pass, and shadow mode agrees with the shell on every merge decision for three days |
| **5. Traveling mode** | `travel-cycle`, routing and the App broker's checks | One repository runs on it for two days, then the other six |
| **6. The rest** | Remaining scripts ported or deleted, then the shell engine removed | No script in `skills/` is more than a launcher |

Phase 2 can run beside phase 1: they share only the workspace. In shadow mode both versions run, the
shell decides, and every disagreement is logged.

State moves once, in phase 4: an import reads the campaign files (41 GB across every repository, most of
it build output and evidence that stays where it is) and leaves them in place until the shell engine is
gone.

## mek

mek's next two steps are a webhook receiver and posting a check as the App. Both are GitHub code waaagh
needs too, so they are written once, in `waaagh-github`:

- **waaagh supplies:** typed webhook events and their signature check, App and installation tokens, the
  client with its budget, checks and statuses, and the cache rules behind a `Store` trait.
- **mek supplies:** the HTTP endpoint, a Postgres `Store`, runners and result reuse.
- **Direction:** mek depends on waaagh, never the reverse. waaagh works with no mek. When mek is there,
  the daemon subscribes to it for events in place of `gh event listen`.
- **Pin:** an exact git commit, like mek's `tear-pbt`. crates.io can wait until a second project needs it.
- **Order:** webhook types and signatures, tokens and posting checks come first in phase 1, so that mek's
  step 1 can start on them.

mek holds the App's private key as a Fly secret. waaagh's local daemon keeps using the Keychain. The
library takes a token source and never stores or logs a key.

## Risks

| Risk | Answer |
|---|---|
| A rewritten safety rule allows something the shell denied | Shadow mode, the corpus, fail closed, and one setting to go back |
| A stale cache merges the wrong commit | Live read before every write, and the expected commit in the merge call |
| The shell engine keeps moving while it is being ported | Freeze features in a script once its port starts. Fix only bugs that block work, with a bats test the port inherits |
| Two engines for months | A phase ends by deleting its scripts, not by adding a second path |
| The binary is missing where a routine runs | The launcher falls back to the script until phase 6 |

## Open work this affects

- **#636** (`gh event listen`) feeds the cache. It is worth finishing in shell now.
- **#638 to #645, #584 and #609** (lane-safety's parser, corpus and follow-ups): the corpus and the
  decision log become phase 2's parity test. The parser fixes are better made once, in Rust.
- **#492, #488 and #498** (a model of the whole protocol and traces checked against it) are the input to
  phase 4's tear tests.
- **#112** (slow suites) ends when the suites run against a compiled program.
