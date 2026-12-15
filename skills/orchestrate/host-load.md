# Host load: admission, attribution, worktree budget

Read with the "Host load" section of `SKILL.md`. That section covers gates and heavy builds; this
file covers when a new lane may start, what the load is made of, and how many worktrees a host can
carry. Learned on a campaign where the 1-minute load sat at 80 to 130 on a 16-CPU Mac for hours
and no lane was the cause.

## Admission: number and cause

Before starting a lane (and in every tick that wants to refill), run:

```bash
"$SCRIPTS/host-load.sh"          # exit 0 ADMIT, 3 HOLD, 4 BACKOFF, 5 spectra missing or failed
```

The readings and the attribution come from spectra (`spectra load --json`, required; #330): the
load, CPUs and available memory, what leads the CPU table, the top processes and the process
families (Xcode, simulator, emulator, build tools). The admission rules below are waaagh's.

`triage-tick.sh snapshot` runs it too: its last line is `host <verdict> cause=<c> ...`, and a
HOLD or BACKOFF turns the `dispatch=<n>` reason into `host-hold`.

- **Admit** only with the 1-minute load below 1.5x the CPU count and at least 8 GB free (spectra's
  available memory; when it cannot be read, memory holds nothing).
- **Lag re-check, opt in.** `host-load.sh --lag-admit` (or `HOST_LOAD_LAG_ADMIT=1`) re-reads a
  HOLD for load alone against the host-wide CPU measured over `--recheck-wait` (default 2 s;
  `/proc/stat` samples on Linux, `top -l 2` idle% on macOS, at least 1 s there). At most 0.6 x CPUs
  busy (`HOST_LOAD_LAG_MAX_BUSY`) becomes ADMIT with reason `lag-admit`: the 1-minute load lags
  lanes that just finished (#445). `triage-tick.sh` and `update-pace.sh` pass it; `boot-slot.sh`
  does not. Memory holds are never lifted this way.
- **Hold** (exit 3): start nothing new, keep running lanes. **Back off** (exit 4, under 4 GB
  free): start nothing and let running lanes finish before refilling.
- **Device slots:** a third device slot per platform only at 12 GB free or more; the
  `device-slots` row says 2 or 3. Pass it on to `triage-tick.sh --device-slots`.
- A hold is never just a number. Report the `cause` and `hint` rows in the status: the top
  processes by CPU and by RSS, each tied to the worktree it runs in, and the `family` rows.

## Acting on the cause

| `cause` | What it means | What to do |
|---|---|---|
| `indexing` | `fseventsd` or Spotlight (`mds`, `mds_stores`, `mdworker`) leads, usually churning on many worktrees full of `node_modules` and build output | Shrink the worktree set first (`wt-cleanup.sh --apply`). Then move the rest under a `.noindex` root Spotlight skips (`wt-root.sh migrate`, dry run first; see [Worktrees out of Spotlight](#worktrees-out-of-spotlight)). Only then raise an owner blocker: exclude the worktree root from Spotlight (System Settings > Spotlight > Search Privacy). `fseventsd` keeps its memory until a restart, so if its RSS stays high, ask the owner to plan a reboot. Waiting does not fix it. |
| `lanes` | Processes whose working directory is in a lane worktree lead | Hold; check gates go through `gate-slot.sh` and that finished lanes stopped the PIDs they started. The worktree column names the lane. |
| `ci-runner` | A self-hosted CI runner on this host leads (spectra names it since v0.1.0, kaeawc/spectra#603) | Lower the lane cap while it runs; do not look for a runaway lane. |
| `other` | Something outside the lanes leads (a backup, a browser, an IDE) | Tell the owner what it is. Do not stop it. |
| `idle` | Nothing leads the CPU table | The load is falling or was brief: read it again before holding. |

These are owner actions or waits. Nothing in this file kills, renices or quits a process.

## Debugging load and processes with spectra

A HOLD gives a cause and a hint. When the next step is not obvious, ask spectra (required, #329)
instead of reaching for `ps`, `lsof` or `top`. Each CLI command takes `--json`; the MCP tools
(the plugin's `spectra` server, `spectra-mcp`) answer the same questions from inside a session.

| Question | CLI | MCP tool | Then |
|---|---|---|---|
| Who is loading the host, by worktree and family? | `spectra load --root <worktree root>` | `load` | As the cause table above |
| What is one lane's process tree doing? | `spectra lineage <pid>`, `spectra process` | `lineage`, `process` (`tree`, `sample`) | A runaway child the lane started: message the lane to stop that PID |
| Who holds a port, a file or a device path? | `spectra owner :8080`, `spectra owner <path>` | `owner` | Another lane's: leave it and pick another port or device |
| Something keeps spawning short-lived processes | `spectra spawns --pid <pid> --duration 10s` | `spawns` | Name the parent in the report; a lane's retry loop is the lane's to stop |
| A Gradle or Kotlin daemon misbehaving | `spectra jvm` (`gc_stats`, `thread_dump`) | `jvm` | Let it idle out or stop that PID; never `gradle --stop` |
| Memory pressure or swap | `spectra memory` | `memory` (macOS, and Linux from spectra v0.1.2) | Under the backoff line: start nothing, let lanes finish |
| Out of file descriptors or PTYs | `spectra system` | `system` | Tell the owner; restart nothing yourself |
| How has one PID's memory trended? | `spectra memtrace <pid>` | `metrics`, `process` (`history`; daemon) | Growing without bound: report the lane and PID |
| What is left over after lanes finished? | `spectra orphans --root <worktree root>` | `orphans` (`origin` names the starter) | The tick's `orphans` line (#332, `started-by=` names who started each group): tell that lane to stop its PIDs; kill nothing yourself |
| What is orphaned anywhere on this host? | `orphan-sweep.sh` (reads `spectra orphans --root /`) | `orphans` | The tick's `host-orphans` line (#562): past the threshold, give the owner its evidence file and its literal `orphan-sweep.sh kill --evidence` line, which re-checks start times and prints the `kill` line; kill nothing yourself |
| Which processes (with their descendants) sit idle? | `spectra idle --root <worktree root>`, `spectra idle --pids <pid,...>` | `idle` | The tick's `slot-stalled` line (#333): message the lane named by the slot's label to stop |
| Which emulators, adb devices and booted simulators are there? | `spectra devices --root <worktree root>` | `devices` | A device no lane's lock records: tell the owner; `device-lock.sh check` reads it (#369) |
| What looks wrong at all? | `spectra whatswrong` | `diagnose`, `triage` | Follow its next steps; file a spectra issue when it cannot answer |

Every row ends in one of: pause or message a lane, lower the lane cap, or tell the owner. Spectra
never kills, and neither do you: only a lane stops the PIDs it recorded.

## Worktree budget

Every worktree adds files for the indexer and the file-event daemon to watch. Removing 18 finished
worktrees (12 GB) took the load from about 120 to 32 within minutes.

- **Cap live worktrees** by count and size. A starting point for one machine: 30 worktrees or
  60 GB; lower it when `indexing` keeps showing up.
- **Collect finished worktrees every tick**:

  ```bash
  "$SCRIPTS/wt-cleanup.sh" --repo-dir <main checkout> --older-than-hours 2 --pr-closed \
    --max-count 30 --max-gb 60 --apply
  ```

  Finished means: the branch's PRs are all merged or closed, the tree is clean, its HEAD is
  pushed, and it has been idle for 2 hours or more. A squash- or rebase-merged lane, whose HEAD is
  on no remote branch once its branch is deleted, counts as finished when it is proven merged into
  `origin/<default>` (#393): HEAD is an ancestor of it, every commit is patch-equivalent
  (`git cherry`), merging HEAD changes nothing (`git merge-tree`), the lane's whole diff is one
  squash commit there, or a merged PR has HEAD as its head. Each row names the proof. A lane
  subject that landed as `<subject> (#N)` with PR N merged is only `likely merged`: listed, and
  removed only with `--include-likely` after the owner has looked. Fetch first: the proofs read
  `origin/<default>` as last fetched. Exit 3 means the budget is still exceeded after
  collection: start no new worktree until it is back under, and report the budget row.
- Over budget is not a reason to remove an unfinished tree. Finish or close its PR first.
- **Outside a campaign, the session start says so** (#395). The plugin's SessionStart hook
  (`scripts/wt-session-hint.sh`) prints one line when the session's repository has finished
  worktrees: `waaagh: N merged, M likely merged worktrees in <repo> - review with wt-cleanup.sh
  --repo-dir <main checkout>`. It reads a cached dry-run report,
  `<state root>/wt-reports/<repo>-<cksum of the git common dir>.tsv`, and trusts it for 12 hours
  (`ORCHESTRATE_WT_REPORT_TTL`). A missing or stale report is refreshed by a detached background
  process: `git fetch origin` (`ORCHESTRATE_WT_REPORT_FETCH=0` skips it), then
  `wt-cleanup.sh --pr-closed`, falling back to the local proofs when the GitHub repository cannot
  be told. One refresh runs at a time per report. The hook itself never waits on `gh` or a fetch,
  and nothing it starts removes a tree: removal stays `wt-cleanup.sh --apply`, after the owner
  agrees. Measured cost of the hook (median of 50 starts, Linux): about 19 ms on bash 5 and 26 ms
  on bash 3.2 with a fresh report, and 24-28 ms when it starts a refresh.

## Exclusive classes

Some checks must never run at once on one host, even when gate slots are free. Database-backed
suites, schema and migration checks, and code generators can share one local database, port or
output directory. Two lanes running them together fail each other in ways that look like flaky
tests. Such a check names an exclusive class (#396):

```
"$SCRIPTS/gate-slot.sh" --class db -- bun test:integration
```

- **What a class holds.** The command holds the class's one slot (`<slot dir>/class-db`) and a
  normal gate slot. It keeps the gate slots' guarantees: a bounded `--wait` (then exit 75, naming
  the holder's label and PID), reclaim of a holder that died or whose PID was reused, and nothing
  killed. `--class` can be repeated. Names use lower-case letters, digits, `.`, `_` and `-`.
- **`push` is the reserved class for pre-push hooks and pushes (#445).** The slot directory is
  per host, so `gate-slot.sh --class push -- git push` lets one push gate run at a time across all
  lanes and repos; a full-suite pre-push hook is heavier than an ordinary gate.
- **Nothing is held while waiting.** Outside any slot, the classes and the gate slot are taken
  together or not at all. A gate waiting for `db` holds no gate slot, so other lanes' gates still
  run.
- **Per repo**, `gate-env.sh` can map commands to classes by defining `gate_class`. It is called
  with the gate's command words and prints zero or more class names:

  ```bash
  gate_class() {
    case " $* " in
      *" pytest "* | *"manage.py test"* | *" prisma migrate "*) echo db ;;
    esac
  }
  ```

  These add to any `--class` given. A failing `gate_class`, or a name it prints that is not
  allowed, is a usage error (exit 2).
- **Re-entrant.** A gate started inside a command that already holds the class runs in it. The
  wrapper exports `ORCHESTRATE_CLASS_HELD` (`db=<pid>` words), and a marker counts only while that
  PID still holds the slot. A nested gate that needs a class its ancestor does not hold takes it,
  with the same bounded wait, while its ancestor keeps its gate slot. So name the class on the
  outermost gate, which is also the command `gate_class` sees.
- **Gradle, Xcode and cargo commands** take their classes first, then run through `heavy-build-slot.sh`
  as usual, inside them.
- The tick's `slot-stalled` line covers class slots too (`slot-stalled class-db pid=...`).

## Worktrees out of Spotlight

Spotlight does not index a directory whose name ends in `.noindex`, nor anything below it (#394).
Lane worktrees under an indexed directory drive `mds`, `mdworker` and `fseventsd`: one 14-CPU host
with about 60 worktrees showed `cause indexing` at load 20 with no lane running. So every worktree
goes under one root per repository:

- **The root** is `~/worktrees.noindex/<repo>` (`<repo>`: the main checkout's directory name).
  `WAAAGH_WORKTREE_HOME` moves the `~/worktrees.noindex` part; `ORCHESTRATE_WORKTREE_ROOT` replaces
  the whole per-repo root (then it is yours to keep out of Spotlight). `host-load.sh`,
  `triage-tick.sh` and spectra's `--root` read the same root (`orch_worktree_root`), falling back to
  the legacy `<main checkout>/.claude/worktrees` until the new root exists.
- **Create lane worktrees there**:
  `git worktree add "$("$SCRIPTS/wt-root.sh" path <lane>)" -b <branch> origin/<base>`, or in jj
  `jj workspace add "$("$SCRIPTS/wt-root.sh" path <lane>)"`, never `../<repo>-<lane>` beside the
  checkout. A scratch tree (a reviewer's detached checkout) goes in a temp dir (`mktemp -d`).
- **The guard.** The plugin's PreToolUse(Bash) hook `worktree-guard.sh` denies `git worktree add` and
  `jj workspace add` outside a `.noindex` directory, the root or a temp dir, and names the path to
  use, as the lane-safety hook names the lane root. It is on for macOS. `WAAAGH_WORKTREE_GUARD=off`
  turns it off and `=on` turns it on elsewhere. A Bash call that names neither `worktree` nor
  `workspace` costs about 6 ms with no `jq`, of which a bare bash start is about 4 ms. A
  matching call costs about 40-50 ms (Linux, bash 5 and 3.2, median of 40).
- **Existing trees** move with `wt-root.sh migrate`. It is a dry run until `--apply`, and each idle
  tree moves by `git worktree move` into the root. It never moves the main worktree, a locked tree,
  a tree any process works in (spectra `owner --under`, read again before each move) or onto a name
  already taken. For a whole directory of trees, `wt-root.sh migrate --dir DIR --apply` runs
  `mv DIR DIR.noindex && ln -s DIR.noindex DIR` and then `git worktree repair`, so old paths keep
  working through the link.
- **Claude Code's own worktrees** (`--worktree`, `EnterWorktree`, a subagent's `isolation:
  worktree`, background sessions) go to the root too: the plugin's WorktreeCreate hook
  `worktree-create.sh` replaces Claude Code's git logic and runs `git worktree add -b
  worktree-<name> "$(wt-root.sh path <dir>)" <base>` itself (#406), `<dir>` being `<name>` with each
  `/` as a `+`, as Claude Code stores it. `<base>` is Claude Code's default, `origin/HEAD` as last
  fetched (the hook does not fetch), or `HEAD` when `worktree.baseRef` is `"head"`. The gitignored
  files `.worktreeinclude` names are copied (links as links); a failed copy is a note on stderr,
  never a failed worktree. Its rule: never fail where Claude Code's default would succeed, since it
  applies to every repository using the plugin, and never drop, prune or remove a registration it
  did not make in that run (a tree whose directory is gone may be on a volume away for a moment). So
  a linked worktree of the repository holding `worktree-<name>` (checked out, or detached
  mid-rebase, `am` or bisect of it), wherever it is (a `.claude/worktrees/<name>` from before the
  hook included, or the winner of a concurrent create), is reused when it is on disk, not marked
  prunable and its `.git` leads to this repository, but never the main checkout; at Claude Code's
  default location any valid worktree of the repository at the path is reused whatever its branch,
  as the default does; a kept `worktree-<name>` branch is checked out again; a path taken by
  anything else, such as a lane on its own branch in the shared root or any registration (even one
  whose directory is gone), is never touched and `<path>-2`, `-3` ... is used instead;
  `worktree-<name>` held by a tree that is not there fails with git's message, as the default does.
  Known difference: in the lane root a hook tree whose branch was switched or renamed is not resumed
  (a tree there on another branch may be a lane); a fresh `<path>-2` is made instead and nothing is
  lost; a colocated jj checkout gets a git worktree; and when `wt-root.sh` finds no root the tree
  goes to Claude Code's default `<base>/.claude/worktrees/<dir>` (a note on stderr), `<base>` the
  main worktree, else (bare, `--separate-git-dir`, submodule) the checkout's top. It needs no `jq`:
  python3 when it can import json, else a bash reader of the payload's top-level string fields,
  which refuses a value with a `\uXXXX` escape. It refuses only what the default cannot do either:
  an empty name, a control character, a leading `-`, an empty, `.` or `..` part, and a directory
  outside git. **Off switch:** `WAAAGH_WORKTREE_HOOK=off` in the environment puts the trees in
  Claude Code's default `<base>/.claude/worktrees/<dir>` with the same branch and base, without
  uninstalling the plugin. Its WorktreeRemove half runs `git worktree remove` (never `--force`: a
  tree with changes is kept and reported) and `git branch -d`, only for a linked worktree of this
  repository (bare repositories included) below the root or the `<base>/.claude/worktrees` create
  uses, that has its `worktree-<name>` branch checked out; a lane on any other branch is left alone.
  Claude Code does not run WorktreeRemove when a subagent finishes: those trees stay for
  `wt-cleanup.sh`, like any lane tree.
- **Older Claude Code** without the WorktreeCreate event (or a plugin hook it does not load, such as
  `--worktree` with `--tmux`) still creates `<repo>/.claude/worktrees/<name>`, which no Bash hook
  sees. The fallback: run `wt-root.sh migrate --dir <main checkout>/.claude/worktrees --apply` once
  (it creates the link pair when the directory does not exist yet). The trees then land in
  `.claude/worktrees.noindex` through the link, and the guard accepts the path where the link lands.

## Lane-private build output

Lanes on one host must never share a build output directory. An iOS lane once failed with a
missing `.pcm` module file: its derived-data path in `/tmp` was shared with other lanes, so it
read another lane's half-built module cache. A shared default looks like a flaky or broken build
and costs a whole lane run to diagnose. So this is not left to each lane's judgment:

- **Every gate gets a lane-private directory.** `gate-slot.sh` and `heavy-build-slot.sh` export
  `ORCHESTRATE_LANE_BUILD_DIR` (`<state dir>/build/<lane id>`; `ORCHESTRATE_BUILD_ROOT` moves the
  root) and point each tool's output into it. The lane id is the worktree's name plus a checksum of
  its path, or `ORCHESTRATE_LANE_ID`. Commands that run outside the gate wrappers do not get it.
- **Defaults ship as data**, in `scripts/build-dirs.tsv`: `TMPDIR` and `XDG_CACHE_HOME` for every
  gate, `-derivedDataPath` for `xcodebuild` (derived data and its module cache), the fastlane
  derived-data variables, and `--project-cache-dir` for Gradle. Gradle's `build/` directories are
  already inside the worktree. An argument the command already passes (an explicit
  `-derivedDataPath`) is kept, with a note on stderr; make sure it is lane-private.
- **Per repo**, put a table at `<state dir>/<owner>__<repo>/build-dirs.tsv` (next to
  `gate-env.sh`). It replaces the defaults, so start from a copy. Rows are
  `MATCH<TAB>KIND<TAB>NAME<TAB>VALUE`. MATCH is `*` or tool names joined by `|`. KIND is `env`
  (export) or `arg` (inserted after the tool word). VALUE may use `{dir}`, `{id}` and `{worktree}`.
  `ORCHESTRATE_BUILD_DIRS=<file>` names another table, and `ORCHESTRATE_BUILD_DIRS=off` turns
  this off. `gate-env.sh` is sourced afterwards and can override any of it.
- A tool reached only inside a `bash -c` string gets the env rows but not the argument rows. Run
  the tool as the gate's own command (`gate-slot.sh -- xcodebuild ...`), or have the build read
  `$ORCHESTRATE_LANE_BUILD_DIR`.
- **Cleanup.** `wt-cleanup.sh` lists a lane's build dir as a `build` row once its worktree is
  gone, whether it removed the worktree or someone else did. It also lists it while the worktree
  still exists when the lane is finished (#446): the lane's row in `<state dir>/<owner>__<repo>/lanes.tsv`
  (`lane-claim.sh`) is `done`, `merged`, `closed` or `abandoned`, or its branch has PRs and none is
  open (merged or closed; one `gh pr list` read, repository from `--repo` or the checkout). With
  `--apply` it removes the dir, unless a process is working inside it (spectra `owner --under`; such a
  dir is kept, with the reason in the row). Only the build dir goes: that rule never removes the
  worktree. Only directories under the build root that have a `.worktree` marker naming an absolute
  path are touched.

## Fast-forwarding the main checkout

`main-sync.sh --repo-dir <main checkout> [--remote origin] [--branch <default>] [--wait SECONDS]`
fast-forwards the owner's main checkout after a merge (#446), so local runs do not use stale code.
It takes a lock in the checkout's git dir (a second call waits up to `--wait`, default 60 s, then
exits 4), skips with a one-line reason (exit 0) when the checkout has tracked changes, is on another
branch or is detached, fetches with `GIT_TERMINAL_PROMPT=0`, and runs `git merge --ff-only`. When
untracked `build/`, `.gradle/`, `target/`, `DerivedData/` or `node_modules/` block the fast-forward
they are moved to `<state dir>/main-sync/<timestamp>/` and it is retried once; any other blocking file
fails (exit 3). It never resets, force-checks-out, stashes or deletes. `merge-pass.sh` runs it after
each merge when given `--main-sync <dir>` or `ORCHESTRATE_MAIN_SYNC=<dir>`; a failure is logged to
stderr and never fails the pass.

## No shared Gradle daemon

Android builds on a host with several lanes once began failing in about 3 seconds with `A problem
occurred starting process 'command .../bin/jlink'` (another lane saw `javap`). The tool ran fine by
hand, and the same build had passed an hour earlier. A Gradle daemon outlives the command that
started it and is reused by every later compatible build on the host, from any lane. This one had
been started inside a lane's sandboxed shell, or on a Homebrew JDK that a `brew upgrade` then
removed, so every build that reconnected to it inherited a broken process environment.

- **`heavy-build-slot.sh` adds `-Dorg.gradle.daemon=false` to `GRADLE_OPTS`**, so a build through
  the gate wrappers starts no daemon that outlives it. `HEAVY_BUILD_GRADLE_DAEMON=1`, or a
  `GRADLE_OPTS` that already sets `org.gradle.daemon`, keeps the caller's choice. One heavy build
  runs at a time, so a warm daemon would save little.
- **A Gradle run outside the wrappers passes `--no-daemon`**, and points `JAVA_HOME` or the
  toolchain at a JDK path that survives upgrades (not a versioned Homebrew Cellar path).
- **A build that fails in seconds with "problem occurred starting process" for a JDK tool** is a
  stale daemon, not the change: re-run it once through the gate (or with `--no-daemon`) before
  reading the code. When a Gradle command fails through `heavy-build-slot.sh`, it asks spectra
  (`spectra jvm --json`) and names any Gradle or Kotlin daemon whose JDK is gone, with its PID and
  missing `java.home` (#335). The Kotlin compile daemon is reused even by a Gradle run with no
  daemon of its own, so this can still happen inside the gate. Outside the gate, run
  `spectra jvm` yourself, or `spectra rules` for the `build-daemon-jdk-gone` finding.
- **Never stop daemons to fix it.** `./gradlew --stop` stops every compatible daemon on the host,
  other lanes' running builds included; the lane-safety hook refuses it in a lane. An idle daemon
  times out by itself.

## One build per commit for verification lanes

A manual-test round once started four device lanes on the same main commit. Each built its own
copy in its own worktree: two or three built the same Android debug APK, plus the iOS runner. Host
load reached 161 on 16 CPUs, which slowed every lane and the CI runners on the host. Lanes that
verify the same tree need its artifacts once, not once each:

- **Build through `scripts/shared-build.sh`** in verification and device lanes:
  `shared-build.sh --class device --name android-debug --artifact app/build/outputs/apk/debug --
  gate-slot.sh -- ./gradlew assembleDebug`. The last stdout line is
  `shared-build<TAB>built|reused|private<TAB><dir>`; point the test at `<dir>` (an APK path
  override, a prebuilt runner path). `--copy DEST` gives a writable copy for a tool that writes
  next to its inputs.
- **Keyed by tree fingerprint** (`fingerprint.sh`: commit plus any uncommitted diff) and a build
  name: `<state dir>/build/shared/<fingerprint>--<name>`. A lane on another commit, or with local
  changes, builds its own.
- **The first lane builds, under a lock**, into a staging dir, and renames it into place after
  writing the `.done` marker. Later lanes wait (bounded, `--wait`; exit 75) for the marker, then
  reuse the read-only artifacts without running the build. A failed build, a missing `--artifact`
  or a killed builder leaves no marker, so the next lane rebuilds. The lock is a flock held for the
  whole build (#523): a lock whose holder died is broken, a live builder's never is, so a hung
  build holds its key until it is killed and waiters exit 75 at `--wait`.
- **Opt-in per class.** `--class` (or `ORCHESTRATE_LANE_CLASS`) names the lane's class; the
  classes in `ORCHESTRATE_BUILD_SHARE` (default `verify device`) share. Implementation lanes
  (`impl`, the default) build into their private lane dir as above, since their trees differ
  anyway. Only artifacts are shared: TMPDIR and tool caches stay lane-private.
- **Cleanup and a disk cap.** After each build, and in `wt-cleanup.sh` as `build` rows, shared
  builds past `ORCHESTRATE_SHARED_BUILD_KEEP` (3, by last use) or `ORCHESTRATE_SHARED_BUILD_MAX_MB`
  (20480) are removed, as are partial builds; the newest and any a process is working inside stay.
  A lane that runs long on a reused build should take `--copy`.
- **Stagger device boots.** Start the build first, then boot devices one at a time rather than
  every emulator at once, through `scripts/boot-slot.sh` (below).

## Cargo targets seeded from a main-branch baseline

Every Rust lane worktree built its whole dependency graph cold: on one host 37 lane `target/` dirs
held 131 GB, and a cold `cargo check --workspace --all-targets` took 28.4 s wall and 113 s CPU
against 19.6 s and 52 s with the dependency units cloned in (#451). A shared `CARGO_TARGET_DIR` is
not the fix: cargo serializes on its lock, workspace crates of different trees share a unit hash,
and path-embedded outputs leak between trees. `scripts/cargo-seed.sh` seeds instead:

- **Dependencies only.** Cargo judges a path crate fresh by mtime, so a cloned target newer than
  the lane's sources marks an edited crate `Fresh` and skips compiling it (a `compile_error!` edit
  went uncompiled). A baseline therefore keeps only registry and git units, which are judged by
  version, features and profile: every path crate's `deps`, `build` and `.fingerprint` entries go,
  and so do `incremental/`, `doc/` and everything else in a profile dir.
- **The baseline**: `cargo-seed.sh baseline --dir <detached checkout of main>` (default command
  `heavy-build-slot.sh -- cargo check --workspace --all-targets`), one per cargo workspace, at
  `<build root>/cargo-baseline/<repo>/<ws>/<key>/`. The key hashes `rustc -vV`, `Cargo.lock`,
  the `.cargo/config.toml` files, the `[profile.*]` tables, `RUSTFLAGS` and `CARGO_*`; a key that
  exists is reused, so run it nightly and on a lock or toolchain change. It builds in a tmp dir,
  writes `.done` and renames into place; the last two keys stay.
- **The seed**: with `ORCHESTRATE_CARGO_SEED=1`, `cargo-seed.sh seed --dir <worktree>` right after
  `git worktree add` (the WorktreeCreate hook runs it for Claude Code's own trees). It clones
  `deps`, `build` and `.fingerprint` (APFS clones, never hard links) from the exact key, else the
  newest baseline of the same toolchain. It never seeds a tree with changes or a `target/`, and
  runs the repo's `scripts/worktree-init.sh` instead when there is one. Off by default until a
  pilot shows no seeding-attributed failures.
- **Recovery, narrowest first.** `cargo-seed.sh classify < log` names the signature and its fix:
  E0460 or E0786 `cargo clean -p <crate>`; an incremental ICE, delete that `incremental/`; rustdoc
  "invalid template", delete `target/*/doc`; E0463 for core or std is a missing `rustup target`,
  never a clean. Retry once; never retry an ordinary compile error. Only when the narrow fix also
  fails, `cargo-seed.sh quarantine --dir <workspace>` renames `target` to
  `target.quarantine-<epoch>`, records it, adds `target.quarantine-*/` to the checkout's
  `info/exclude` (so the tree stays clean and `git add -A` never takes it), and reseeds; retry once
  more. A gate gets all of this by running its cargo command through
  `cargo-seed.sh recover --dir <workspace> -- "$SCRIPTS/gate-slot.sh" -- cargo test ...`: it
  classifies a failure, applies the narrow fix and reruns once, quarantines and reruns a last time
  when the fix did not hold, and never reruns an ordinary error. Each step is a `cargo-seed` row on
  stderr; the exit code is the command's last.
- **Budget.** `cargo-seed.sh sweep --dir <worktree>... [--apply]` removes quarantined targets after
  24 hours unless a process is inside, prunes `target/*/incremental` above 3 GB unless a process
  works in that workspace (a running cargo would lose it mid-build), and reports target size (du,
  which counts shared clone blocks again) against free space (df). `wt-cleanup.sh --cargo` runs it
  over the main and every worktree that stays; a worktree it removes takes its `target/` and
  quarantined targets with it (both ignored). On cloud and Hive VMs set `CARGO_INCREMENTAL=0` and
  `CARGO_PROFILE_DEV_DEBUG=0`.
- **Nightly refresh.** Keep one detached checkout of the default branch for the baseline (never a
  lane) and, on hosts that opted in, schedule `git -C <it> fetch -q origin && git -C <it> checkout
  -q --detach origin/<default> && cargo-seed.sh baseline --dir <it>` nightly (launchd or cron, set
  up by the owner). An unchanged key is reused, so a run with no lock or toolchain change costs only
  the key.

## Device boots are gated on load

Three local lanes once booted simulators within the same minute: a watchOS simulator, an iOS 18
simulator for a runtime matrix, and a foldable. The 1-minute load on a 16-CPU Mac went from about
25 to 235. The device-lane cap (4) was not exceeded: one matrix lane may boot several runtimes, and
each boot starts many CoreSimulator processes, most of them after the boot command has returned.
With ten lanes and one heavy-build slot the load still reached 130 when a boot, a test run and a
build overlapped. The lane count is the wrong unit; booted devices and boots per minute drive it.

- **Every boot goes through `"$SCRIPTS/boot-slot.sh" -- <boot command>`**: one boot at a time on
  the host, started only while the 1-minute load is below 3x the CPU count (48 on 16 CPUs;
  `--load-factor`, `ORCHESTRATE_BOOT_LOAD_FACTOR`), and the slot is kept 30 seconds afterwards
  (`--settle`) so the next boot does not land on this one's start-up. Bounded wait (`--wait`,
  default 900 seconds); exit 75 means it did not start: report it, do not retry in a loop.
- **It also counts devices** (spectra's `devices` block, kaeawc/spectra#602, read through
  `host-load.sh`'s `devices` rows): a boot waits while the host has 4 or more devices booted
  (`--max-booted`, `ORCHESTRATE_BOOT_MAX_BOOTED`) or 3 or more booted in the last 5 minutes
  (`--max-boots`, `ORCHESTRATE_BOOT_MAX_RECENT`), as well as while the load is high (#334).
- **One booted device per lane.** A matrix over runtimes or devices runs them one at a time,
  shutting each down before booting the next. `boot-slot.sh` says so when the lane's own worktree
  already has a device booted.
- **Device locks are per device** (`device-lock.sh claim --device <id>`, #563): a lane claims each
  device it creates at creation and a shared device by name, so lanes on their own devices never
  wait on one another. Only a whole-host measurement claims `--host`; it is refused until no
  device claim is live, its own name's included (release them first), and it records the
  devices it uses with `device-lock.sh record` (#616), so run it on a drained host. While it holds, `boot-slot.sh` makes every
  other holder's boot wait (#616), without holding the boot slot while it waits. A claim is the
  boot's own when its name is passed (`--lock-name`, or `ORCHESTRATE_DEVICE_LOCK_NAME`), its token
  is `ORCHESTRATE_DEVICE_LOCK_TOKEN` (never its holder PID: sibling lanes share one `claude`
  ancestor), so a lane that claims and then boots passes `--lock-name`; a claim with `--device` under the caller's own host claim records the device there.
- **A host claim is host-wide** (#626): it lives in `<state root>/host-claim.lock`
  (`~/.claude/orchestrate/host-claim.lock`), whatever repo the claimant or the booting lane is in,
  or outside any repo. Device locks stay per repo; a host claim is refused while a device lock is
  live in any repo dir under the state root, and a device claim in any repo is refused while the
  host claim is live (one flock, `host-claim.lock.flock`, orders them). A `--state-dir` or `--path`
  that names a repo's own file under the state root (as `travel.sh` does) still sees the host
  claim. `ORCHESTRATE_DEVICE_LOCK_DIR` (or `--state-dir`/`--path`) naming a dir outside the state
  root instead keeps everything, the host claim included, in that one dir: a claim made there is
  not seen by callers that do not name it, so set it for every party or for none. A checkout whose
  repo cannot be read (several remotes, gh offline) warns and uses `<state root>/device.lock` for
  its device locks. `boot-slot.sh` resolves the files once (`device-lock.sh where`), so its
  polling makes no gh call. Older plugin copies read only their repo's `device.lock`: while the
  host claim is live, that file in the claimant's repo (and in any repo where a current copy has
  since run a claim, release or record, or a status or check that replaced an out-of-date copy)
  holds a copy of the host lock, which every older copy there reads as the live holder,
  so it claims no device and no host. An older copy in another repo does not see the claim (it
  never saw another repo's), and one run under the claimant's own name can record into or release
  the copy rather than the claim.
- **The gate is in the lane's brief**, not left to the orchestrator noticing a spike
  (`roles/verification.md`, `roles/verify-batch.md`).
- **On a spike, pause lanes; do not abort them.** Message the running device lanes to stop
  starting new boots and builds until `host-load.sh` admits again. An aborted lane loses its booted
  device and its build, and rebuilding both is the load you were trying to shed.

## Never remove a worktree someone is in

A cleanup once removed the worktree a live orchestrator session was using as its working
directory; the session lost its cwd until the directory was recreated. `wt-cleanup.sh` therefore:

- keeps any worktree that is a process's working directory, or contains one, as spectra reports
  it (`spectra owner --under <worktrees> <build root>`, #331);
- asks again for that one tree immediately before each `git worktree remove`;
- removes nothing when spectra cannot answer (missing, too old for `--under`, or failing).
  Spectra's "none visible, some processes unreadable" (other users' processes) counts as none:
  only this user's processes work in this user's worktrees;
- never passes `--force`, so git also refuses trees with changes.

A session that must keep its worktree regardless (for example while it sits idle for hours)
locks it: `git worktree lock --reason "<session>" <path>`. Locked worktrees are never removed;
unlock when done. Do not delete worktrees with `rm -rf`; go through the script.
