# waaagh

Two things live here. Both run the owner's repositories; the second will replace the first's scripts.

- **The plugin**: `skills/`, `hooks/`, `models/`, `dev/`, `actions/`. Shell scripts with bats tests.
  Its rules and checks are in [README.md](README.md#development) and `.claude/briefs/`.
- **The hosted service**: `crates/`, `apps/`, `ci/`, `scripts/`, `fly.toml`. Rust, from the
  [rust-build template](docs/template.md). Only the deployable skeleton exists. The plan is
  [docs/hosted-service.md](docs/hosted-service.md); everything below is about the service.

## Next

In this order, each its own pull request:

1. Sign-in with GitHub, for the owner's account only.
2. The method table, the CLI's `call`, and MCP over stdio, from the template.
3. The Rune web app, compiled to WASM, with one page: the service's health.
4. `waaagh-github`: webhook types and signatures, App tokens, posting checks. mek depends on it.

## Working rules

- Work on a branch and open a pull request: it squash-merges once `ci` and `scripts` are green and
  the review says ship. Never push to `main`: a push there deploys.
- The repository and the service are public. Never commit, print or log a secret; the service's are
  Fly secrets (docs/hosting.md). No private names, paths or emails in a file or a commit.
- A public route (`router` in `waaagh-server/src/api.rs`) shows nothing internal and does nothing for a
  stranger: one that needs a secret checks it first and refuses when it isn't set. Metrics and
  probes go on `internal_router`.
- A secret has no default in the source. `waaagh serve` refuses to start without one it needs, and says
  which variable to set.
- Nothing asks the database on a timer while waaagh is idle: that keeps Neon awake (docs/hosting.md).
- The service never runs a repository's code: it holds merge rights. Agents and mek's runners do.
- CI runs strangers' pull requests: no secret, no environment, no `pull_request_target`.
- New dependencies go in root `[workspace.dependencies]` with `default-features = false` and only
  the features used; crates reference them with `{ workspace = true }`. Never add a crate that
  pulls `aws-lc-rs`/`aws-lc-sys` — TLS stays on `ring` (`cargo tree -i aws-lc-rs` must fail).
- One version of every crate (`deny.toml`). If a bump would duplicate a crate a framework also uses,
  match the framework's version and add a Dependabot `ignore`. A `skip` in `deny.toml` only for
  duplicates we can't control, with a reason.
- Time goes through `waaagh_core::clock::Clock`, sleeps in retry through `Sleeper`: tests use fakes,
  never real waits.
- Tests that need real threads, sockets or processes follow `docs/timing-tests.md`: wait on the
  event (`waaagh_core::wait::until`), with wall time only as a generous cap. Retries stay off.
- Keep integration tests in `apps/waaagh/tests/e2e.rs` (one binary). Prefer unit tests in-module.
- Parsers, codecs and state machines get tear property or model tests (`props`/`model` modules,
  fake clock only); a bug they find gets a named regression test (docs/development.md).
  TLA+, loom, Kani: docs/verification.md.
- Data-layer behavior is checked against the real server, not only the fake: write the test once
  as `*_on_test_backend`, opening its store through `test_database()`. Passing on the fake but
  failing on Postgres is a bug.
- A migration must leave the version before it working: deploys roll back, migrations don't.
- Tests leave nothing behind and read nothing from the host. Files go in an
  `waaagh_testkit::Scratch`; a child that may start its own uses `waaagh_testkit::spawn_group`. CI runs
  tests under `scripts/leak-check.sh`.
- Platform code: gate the glue, never the logic (pattern: `waaagh_tls::keyfile`).
- Sizes from outside (network, files, CLI) use checked math: a module that parses them sets
  `#![deny(clippy::arithmetic_side_effects)]` and uses `checked_*`/`try_from`.
- Line coverage has a floor (`COVERAGE_FLOOR`, `make coverage`): raise it, never lower it.
- No `unsafe` outside the crates in "Unsafe boundaries" below (`scripts/check-unsafe.sh`).
- A number in a doc was measured: say when, where and with which command.

## Layout

Parallel PRs conflict on shared append points and long lines, not on code:

- One item per line, sorted where order doesn't matter. No length-typed arrays (`[T; N]`) for
  registries.
- A new entry goes in its own file where the tool allows it: migrations in
  `crates/waaagh-db/migrations/`, a subcommand in `apps/waaagh/src/cmd/`.
- Tables that mirror code are checked against it: the README's command and route tables (e2e).

## CI and deploys

Three jobs: `check`, `policy` and the required `ci`. Add a step, not a job: each Rust job compiles
the workspace again. What was cut is in docs/ci.md. When CI passes on main, `deploy.yml` deploys that
commit to Fly.

## Build & validate

```bash
cargo c                      # check --all-targets
cargo t                      # nextest run (or: cargo test)
cargo lint                   # clippy --all-targets -D warnings
cargo fmt --all
cargo deny check             # dependency policy (make tools installs it)
scripts/prepush.sh           # CI's commands for what changed (hook: make hooks)
# On real servers: WAAAGH_TEST_DATABASE_URL and WAAAGH_TEST_VALKEY_URL set, as CI's `check` does
cargo nextest run -p waaagh --features postgres,valkey --test e2e -E 'test(/postgres|valkey|on_test_backend/)'
```

After any change: `cargo c && cargo lint && cargo t`. Before pushing: `scripts/prepush.sh`.

When Rust changed, a quicker check (`cargo install one-unit --version 0.2.0 --locked`; docs/hosted-service.md):
`one-unit affected origin/main --ignore skills --ignore hooks --ignore models --ignore dev --ignore actions --ignore .claude --ignore .claude-plugin --ignore .mcp.json --ignore testdata`.
Exit 125 is "can't tell", never "passed" (nothing ran: call it only when Rust changed; CI still runs
everything). Main is red: `one-unit test <crate>::<target> <test> --range <green>..<red>` finds the commit.

## Unsafe boundaries

The only paths allowed to use `unsafe`; a new one follows docs/unsafe-boundaries.md.

None yet: no crate may use `unsafe`.

## Map

- `apps/waaagh` — CLI; one module per subcommand under `src/cmd/`. `serve` is what Fly runs.
- `crates/waaagh-classify` — which CI jobs a change needs (`changes.sh`'s rules), per-job inputs, audit of files tests read (`ci/runtime-reads.txt`).
- `crates/waaagh-client` — `HttpClient` (custom TCP+TLS connector, ALPN h2), `loadgen`.
- `crates/waaagh-core` — clock, idgen, random, retry, circuitbreaker, ratelimit, kv, eventbus, paginator, stats, wait.
- `crates/waaagh-db` — Postgres pool + TLS (feature `postgres`), golang-migrate-compatible migrations, `ValkeyCache` (feature `valkey`).
- `crates/waaagh-jobs` — background jobs: `MemStore`, `PgStore` (feature `postgres`), `Runner`, the `Store` contract suite.
- `crates/waaagh-server` — axum routers, public and internal (`api.rs`), the static page, serve loop, probes.
- `crates/waaagh-telemetry` — logs, OpenTelemetry (feature `otel`), Prometheus metrics.
- `crates/waaagh-testkit` — test support (dev-dependency only): `Scratch`, `spawn_group`.
- `crates/waaagh-tls` — rustls (ring) configs, self-signed certs, key file permissions.
- `fly.toml`, `.github/workflows/deploy.yml` — hosting (docs/hosting.md).
