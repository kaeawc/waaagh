# CI

The service's CI is three jobs in one workflow, `ci.yml`, for pull requests and pushes to main. The
plugin's shell engine has its own workflows (`test.yml`, `lint.yml`, `models.yml` and others). One Rust job
compiles the workspace once; more of them would each compile it again.

| Job | What |
| --- | --- |
| `check` | rustfmt, clippy (default and all features), docs, every test, the data-layer tests on Postgres 17 and Valkey 8 |
| `policy` | what compiles nothing: workflows, shell scripts, spelling, links, `unsafe`, `repo-rules.toml`, `Cargo.lock` (lock-rules), `cargo deny` (with RustSec advisories), `cargo shear`, TLC |
| `ci` | red if either failed. The one check to require, beside the plugin's `scripts` |

`deploy.yml` adds one job after CI passes on main ([hosting.md](hosting.md)).

The repository is public, so CI runs strangers' code. It has a read-only token and no secret, and
only a push to main writes a cache.

A pull request runs only the steps its files can affect. One list says which files need which
check: `ci-verdict.toml`, read by the pinned [ci-verdict](https://github.com/tinkworks/ci-verdict)
(`scripts/ci/verdict.sh`). `scripts/ci/changes.sh` asks it as the first step of `check`, `policy`
and test.yml's `scripts`, so a docs-only change still reports green. The checks are `rust`
(`check`), `scripts` (the plugin's suites), `tla` and `loom`. A file no rule covers, or a change
to `ci-verdict.toml`, runs every check. If the plan can't be made (no download, a bad config),
`changes.sh` says so in a warning and runs everything. Main runs everything.

`scripts` is required, so the job always starts and skips its steps when the plan says so. Besides
the plugin's own files, its suites read `README.md`, `docs/formal-verification*.md`,
`.claude/settings.json`, `.mcp.json`, the plugin manifests, `testdata/` and some workflows: those
are in its list too.

`waaagh-classify` reads the same file with ci-verdict as a library. Its tests fail when a tracked
file has no rule, a file with loom tests doesn't plan `loom`, or a Rust test reads a file whose
change would skip that test. Pushes to main coalesce: while a run goes, the newest push waits and
replaces an older waiting one.

## What was cut

The template runs these; waaagh doesn't. The right column is how to do it by hand.

| Cut | Why | By hand |
| --- | --- | --- |
| `Release`, `Changelog`, the `semver` job | nothing is published | |
| `Template`, `Strip` | they test the template itself | |
| `Hosts` (macOS, Windows), `i686`, cross-target clippy | waaagh runs on x86_64 Linux only | `scripts/cross-clippy.sh <target>` |
| `Web` and the browser tests | there is no web app | |
| `integration` on Postgres 15, 16 and 18 | Neon runs one major; `check` has 17 | `WAAAGH_TEST_DATABASE_URL=... cargo t` |
| `features` (each feature alone) | two feature sets are built: the default and all | |
| `coverage` | a second full build | `make coverage` |
| `build` | the deploy builds the image | `make docker-dev` |
| `Properties` (nightly) | nobody watches a nightly run here yet | `make props`, `scripts/verify.sh tla-all` |
| `Stress` (weekly) | the same | `make stress` |
| `Reads` (strace after each merge) | a second test run | `waaagh-classify trace --help` |
| `Audit` (daily) | `cargo deny` checks advisories on every run, and Dependabot alerts cover the quiet days | `cargo deny check advisories` |
| `Devup` | tests the local compose stack | `waaagh devup up` |
| `Interaction limits` | it needs a token with admin rights | the repository's Settings, Moderation options |
| Kani | no crate has harnesses, and no job would run them | `scripts/verify.sh kani` |
| Self-hosted runners | waaagh has none | |

## Main is red

The `ci` job's summary lists the merges the run covers. Run the failed step locally at each one,
then fix forward on a branch. A red main deploys nothing.

## Caches

`rust-cache` and the toolchain are saved only from pushes to main, never from a failed run.

## A broken target dir

An odd build failure is often a broken cache, not broken code. `scripts/ci/recover.sh <command>`
runs a cargo step, matches a failure's stderr against the table, applies that row's fix once, says
what it did, and retries once. Locally: `scripts/ci/recover.sh cargo clippy --all-targets`.

| Signature | Fix | Retry |
| --- | --- | --- |
| `E0460` "found possibly newer version of crate", `E0786` invalid metadata | `cargo clean -p` each crate named | once |
| an ICE or panic mentioning `rustc_incremental` or the dep graph | delete every profile's `incremental/` | once |
| `E0463` can't find crate for `core`/`std` | none: `rustup target add <triple>` is missing | never |
| rustdoc "invalid template", a `trait.impl` file, or a failure to modify `doc/` | delete the `doc` directories | once |
| "No space left on device" | prune every `incremental/` | only if that freed space |
| "Blocking waiting for file lock" | none: report who holds the lock | never |

Anything else, an ordinary compile error or a failing test, fails as it would have.

## Tool versions

Every tool CI installs is pinned in `ci/tools.txt`, which `make tools` and `scripts/lint.sh` use
too. Bump by editing the line. Actions are pinned by commit; Dependabot proposes updates monthly.
