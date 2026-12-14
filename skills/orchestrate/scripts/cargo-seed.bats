#!/usr/bin/env bats
# cargo-seed.sh (#451): the baseline key, the .done gate, the path-crate strip, never seeding an
# existing tree, the quarantine rename, recover (the gate wiring), the sweep, and a real cargo run
# proving a seeded tree whose sources have old mtimes still compiles an edit. Run: bats cargo-seed.bats

setup() {
  load test_helper
  SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  T=$(cd "$BATS_TEST_TMPDIR" && pwd -P)  # resolved: macOS /var is /private/var, and cargo-seed prints real paths
  stub_spectra
  : >"$T/spectra-cwds"   # nobody works anywhere
  export PATH="$T/bin:$PATH" ORCHESTRATE_BUILD_ROOT="$T/build" ORCHESTRATE_STATE_DIR="$T/state"
  unset ORCHESTRATE_CARGO_SEED ORCHESTRATE_CARGO_WORKSPACES RUSTFLAGS CARGO_BUILD_JOBS
  # A rustc that answers -vV with $T/rustc-version (a test changes it to change the toolchain).
  echo "rustc 1.90.0 (test)" >"$T/rustc-version"
  printf '#!/bin/sh\ncat "%s/rustc-version"\n' "$T" >"$T/bin/fake-rustc"
  chmod +x "$T/bin/fake-rustc"
  export RUSTC="$T/bin/fake-rustc"
  # A cargo whose metadata lists the path crates a, b (bin b-cli) and the registry crate a-b.
  cat >"$T/bin/fake-cargo" <<'STUB'
#!/bin/sh
[ "$1" = metadata ] || { echo "fake cargo: $*" >&2; exit 1; }
cat <<'JSON'
{"packages":[
 {"name":"a","source":null,"targets":[{"name":"a"}]},
 {"name":"b","source":null,"targets":[{"name":"b-cli"},{"name":"b"}]},
 {"name":"a-b","source":"registry+https://github.com/rust-lang/crates.io-index","targets":[{"name":"a-b"}]}]}
JSON
STUB
  chmod +x "$T/bin/fake-cargo"
  ln -s fake-cargo "$T/bin/cargo"
  # A build command that writes a target as cargo would, and counts its runs.
  cat >"$T/bin/fake-build" <<'STUB'
#!/bin/sh
echo run >>"$BATS_TEST_TMPDIR/builds"
[ "${FAKE_BUILD_FAIL:-0}" = 0 ] || exit 7
d=$CARGO_TARGET_DIR/debug h=0123456789abcdef
mkdir -p "$d/deps" "$d/build/a-$h" "$d/build/a-b-$h" "$d/.fingerprint/a-$h" "$d/.fingerprint/a-b-$h" \
  "$d/.fingerprint/b-$h" "$d/incremental/a-x" "$d/examples" "$CARGO_TARGET_DIR/doc"
for f in liba-$h.rlib liba-$h.rmeta a-$h.d liba_b-$h.rlib a_b-$h.d b_cli-$h b-$h.d; do : >"$d/deps/$f"; done
: >"$d/b-cli"; : >"$d/.cargo-lock"
STUB
  chmod +x "$T/bin/fake-build"
  # The main repository, a detached baseline checkout and a lane worktree.
  git init -q "$T/main"
  printf '[workspace]\nmembers = ["a"]\n\n[profile.dev]\ndebug = 0\n\n[dependencies]\n' >"$T/main/Cargo.toml"
  echo "lock 1" >"$T/main/Cargo.lock"
  echo target >"$T/main/.gitignore"
  git -C "$T/main" add -A && git -C "$T/main" commit -qm init
  git clone -q "$T/main" "$T/base" && git -C "$T/base" checkout -q --detach
  git clone -q "$T/main" "$T/lane"
}

cs() { "$SCRIPTS/cargo-seed.sh" "$@"; }
baseline() { cs baseline --dir "$T/base" --repo r "$@" -- fake-build; }
key_of() { cs key --dir "${1:-$T/base}"; }

@test "key: stable, two 12-hex parts; changes with the lock, profiles, config, RUSTFLAGS and toolchain, not jobs" {
  k=$(key_of)
  [[ "$k" =~ ^[0-9a-f]{12}-[0-9a-f]{12}$ ]]
  [ "$(key_of)" = "$k" ]
  [ "$(CARGO_BUILD_JOBS=3 key_of)" = "$k" ]
  [ "$(CARGO_TARGET_DIR=/x key_of)" = "$k" ]
  [ "$(RUSTFLAGS=-Ctarget-cpu=native key_of)" != "$k" ]
  [ "$(CARGO_PROFILE_DEV_DEBUG=0 key_of)" != "$k" ]
  echo "lock 2" >"$T/base/Cargo.lock"
  k2=$(key_of)
  [ "$k2" != "$k" ]
  [ "${k2%%-*}" = "${k%%-*}" ]
  echo "lock 1" >"$T/base/Cargo.lock"
  sed -i.bak 's/debug = 0/debug = 1/' "$T/base/Cargo.toml"
  [ "$(key_of)" != "$k" ]
  mv "$T/base/Cargo.toml.bak" "$T/base/Cargo.toml"
  mkdir -p "$T/base/.cargo" && printf '[build]\nrustflags = ["-Dwarnings"]\n' >"$T/base/.cargo/config.toml"
  [ "$(key_of)" != "$k" ]
  rm -r "$T/base/.cargo"
  [ "$(key_of)" = "$k" ]
  echo "rustc 1.91.0 (test)" >"$T/rustc-version"
  k3=$(key_of); [ "${k3%%-*}" != "${k%%-*}" ]
}

@test "baseline: builds, strips to registry deps, writes .done, and reuses the key without building" {
  run baseline
  [ "$status" -eq 0 ]
  [[ "$output" == *"cargo-seed	built	$T/build/cargo-baseline/r/_root/"* ]]
  b=$(echo "$output" | awk -F'\t' '$2 == "built" { print $3 }')
  [ -f "$b/.done" ]
  grep -q "^head	$(git -C "$T/base" rev-parse HEAD)$" "$b/.done"
  h=0123456789abcdef
  # Registry crate a-b stays, though its name starts with the member a's.
  [ -f "$b/debug/deps/liba_b-$h.rlib" ]
  [ -f "$b/debug/deps/a_b-$h.d" ]
  [ -d "$b/debug/.fingerprint/a-b-$h" ]
  [ -d "$b/debug/build/a-b-$h" ]
  # Every path crate entry goes: package, lib, bin with a dash.
  [ ! -e "$b/debug/deps/liba-$h.rlib" ]
  [ ! -e "$b/debug/deps/liba-$h.rmeta" ]
  [ ! -e "$b/debug/deps/a-$h.d" ]
  [ ! -e "$b/debug/deps/b_cli-$h" ]
  [ ! -e "$b/debug/deps/b-$h.d" ]
  [ ! -e "$b/debug/.fingerprint/a-$h" ]
  [ ! -e "$b/debug/.fingerprint/b-$h" ]
  [ ! -e "$b/debug/build/a-$h" ]
  # Only deps, build and .fingerprint stay in a profile dir; no doc, no incremental.
  [ ! -e "$b/debug/incremental" ]
  [ ! -e "$b/debug/examples" ]
  [ ! -e "$b/debug/b-cli" ]
  [ ! -e "$b/debug/.cargo-lock" ]
  [ ! -e "$b/doc" ]
  [ "$(wc -l <"$T/builds")" -eq 1 ]
  run baseline
  [ "$status" -eq 0 ]
  [[ "$output" == *"cargo-seed	reused	$b	"* ]]
  [ "$(wc -l <"$T/builds")" -eq 1 ]
}

@test "baseline: a failed build leaves no dir and no .done, and the next run builds" {
  FAKE_BUILD_FAIL=1 run baseline
  [ "$status" -eq 1 ]
  [[ "$output" == *"cargo-seed	failed	"* ]]
  [ -z "$(find "$T/build/cargo-baseline/r/_root" -mindepth 1 -maxdepth 1)" ]
  run baseline
  [ "$status" -eq 0 ]
  [[ "$output" == *"	built	"* ]]
}

@test "baseline: unknown path crates keep nothing, rather than a target that would mark edits fresh" {
  printf '#!/bin/sh\nexit 101\n' >"$T/bin/fake-cargo"
  run baseline
  [ "$status" -eq 1 ]
  [[ "$output" == *"cargo metadata failed"* ]]
  [ -z "$(find "$T/build/cargo-baseline/r/_root" -mindepth 1 -maxdepth 1)" ]
}

@test "baseline: refuses a branch checkout or a changed tree" {
  run cs baseline --dir "$T/lane" --repo r -- fake-build
  [ "$status" -eq 2 ]
  [[ "$output" == *"detached checkout"* ]]
  echo x >>"$T/base/Cargo.lock"
  run cs baseline --dir "$T/base" --repo r -- fake-build
  [ "$status" -eq 2 ]
  [[ "$output" == *"has changes"* ]]
  [ ! -e "$T/builds" ]
}

@test "baseline: keeps the newest two keys and drops partial builds of dead runs" {
  parent=$T/build/cargo-baseline/r/_root
  mkdir -p "$parent/old1-x" "$parent/old2-x" "$parent/k.tmp-999999999"
  : >"$parent/old1-x/.done"; touch -t 202001010000 "$parent/old1-x/.done"
  : >"$parent/old2-x/.done"; touch -t 202101010000 "$parent/old2-x/.done"
  run baseline
  [ "$status" -eq 0 ]
  [[ "$output" == *"pruned	$parent/old1-x	past --keep 2"* ]]
  [[ "$output" == *"pruned	$parent/k.tmp-999999999	"* ]]
  [ -d "$parent/old2-x" ]
  [ ! -e "$parent/old1-x" ]
}

@test "seed: off unless ORCHESTRATE_CARGO_SEED=1" {
  baseline >/dev/null
  run cs seed --dir "$T/lane" --repo r
  [ "$status" -eq 0 ]
  [[ "$output" == "cargo-seed	off	"* ]]
  [ ! -e "$T/lane/target" ]
}

@test "seed: clones deps, build and .fingerprint from the exact key" {
  baseline >/dev/null
  ORCHESTRATE_CARGO_SEED=1 run cs seed --dir "$T/lane" --repo r
  [ "$status" -eq 0 ]
  [[ "$output" == *"cargo-seed	seeded	$T/lane	exact $(key_of "$T/lane")"* ]]
  [ -f "$T/lane/target/debug/deps/liba_b-0123456789abcdef.rlib" ]
  [ -d "$T/lane/target/debug/.fingerprint/a-b-0123456789abcdef" ]
  grep -q "^key	$(key_of "$T/lane")$" "$T/lane/target/.cargo-seed"
  [ ! -L "$T/lane/target/debug/deps" ]
  # A clone, never a hard link: writing the seed leaves the baseline alone.
  echo changed >"$T/lane/target/debug/deps/liba_b-0123456789abcdef.rlib"
  [ ! -s "$(find "$T/build/cargo-baseline" -name 'liba_b-*.rlib')" ]
}

@test "seed: never into an existing target, a changed tree or a tree git cannot read" {
  baseline >/dev/null
  mkdir "$T/lane/target"; : >"$T/lane/target/mine"
  ORCHESTRATE_CARGO_SEED=1 run cs seed --dir "$T/lane" --repo r
  [ "$status" -eq 0 ]
  [[ "$output" == *"	skip	$T/lane	target/ exists"* ]]
  [ "$(ls -A "$T/lane/target")" = mine ]
  rm -r "$T/lane/target"
  echo edit >>"$T/lane/Cargo.toml"
  ORCHESTRATE_CARGO_SEED=1 run cs seed --dir "$T/lane" --repo r
  [[ "$output" == *"	skip	"*"the tree has changes"* ]]
  [ ! -e "$T/lane/target" ]
  mkdir "$T/plain"
  ORCHESTRATE_CARGO_SEED=1 run cs seed --dir "$T/plain" --repo r
  [ "$status" -eq 0 ]
  [[ "$output" == *"	skip	"*"git cannot read"* ]]
}

@test "seed: the newest baseline of the same toolchain when the key is missing, none of another" {
  baseline >/dev/null
  echo "lock 2" >"$T/main/Cargo.lock" && git -C "$T/main" commit -qam lock
  git -C "$T/lane" pull -q
  ORCHESTRATE_CARGO_SEED=1 run cs seed --dir "$T/lane" --repo r
  [[ "$output" == *"	seeded	$T/lane	toolchain "* ]]
  rm -r "$T/lane/target"
  echo "rustc 1.91.0 (test)" >"$T/rustc-version"
  ORCHESTRATE_CARGO_SEED=1 run cs seed --dir "$T/lane" --repo r
  [ "$status" -eq 0 ]
  [[ "$output" == *"	missing	$T/lane	no baseline for "* ]]
  [ ! -e "$T/lane/target" ]
}

@test "seed: every workspace, each from its own baseline; the repo's worktree-init.sh instead when present" {
  mkdir -p "$T/main/desktop"
  printf '[workspace]\nmembers = []\n' >"$T/main/desktop/Cargo.toml"
  git -C "$T/main" add -A && git -C "$T/main" commit -qm desktop
  git -C "$T/base" fetch -q && git -C "$T/base" checkout -q --detach origin/HEAD
  git -C "$T/lane" pull -q
  run baseline
  [[ "$output" == *"/r/_root/"* && "$output" == *"/r/desktop/"* ]]
  ORCHESTRATE_CARGO_SEED=1 run cs seed --dir "$T/lane" --repo r
  [[ "$output" == *"seeded	$T/lane	exact"* && "$output" == *"seeded	$T/lane/desktop	exact"* ]]
  rm -rf "$T/lane/target" "$T/lane/desktop/target"
  mkdir -p "$T/lane/scripts"
  printf '#!/bin/sh\necho init >"%s/init-ran"\n' "$T" >"$T/lane/scripts/worktree-init.sh"
  chmod +x "$T/lane/scripts/worktree-init.sh"
  ORCHESTRATE_CARGO_SEED=1 run cs seed --dir "$T/lane" --repo r
  [ "$status" -eq 0 ]
  [[ "$output" == "cargo-seed	delegated	$T/lane	scripts/worktree-init.sh exit 0" ]]
  [ -f "$T/init-ran" ]
  [ ! -e "$T/lane/target" ]
}

@test "quarantine: renames target, records the event, and reseeds when seeding is on" {
  baseline >/dev/null
  mkdir -p "$T/lane/target/debug"; : >"$T/lane/target/debug/broken"
  ORCHESTRATE_NOW=1700000000 run cs quarantine --dir "$T/lane" --repo r --reason "E0460 after clean -p"
  [ "$status" -eq 0 ]
  [ -f "$T/lane/target.quarantine-1700000000/debug/broken" ]
  [[ "$output" == *"quarantined	$T/lane/target.quarantine-1700000000	E0460 after clean -p"* ]]
  [ ! -e "$T/lane/target" ]
  grep -q "^2023-11-14T22:13:20Z	quarantine	$T/lane	$T/lane/target.quarantine-1700000000	E0460 after clean -p$" "$T/state/cargo-seed/events.tsv"
  # Kept out of git: the tree stays clean, so git add -A cannot take it and a seed is not refused.
  [ -z "$(git -C "$T/lane" status --porcelain)" ]
  [ "$(grep -cxF 'target.quarantine-*/' "$T/lane/.git/info/exclude")" -eq 1 ]
  mkdir -p "$T/lane/target"
  ORCHESTRATE_CARGO_SEED=1 ORCHESTRATE_NOW=1700000100 run cs quarantine --dir "$T/lane" --repo r
  [ "$status" -eq 0 ]
  [[ "$output" == *"seeded	$T/lane	exact"* ]]
  [ -f "$T/lane/target/debug/deps/liba_b-0123456789abcdef.rlib" ]
  [ "$(grep -cxF 'target.quarantine-*/' "$T/lane/.git/info/exclude")" -eq 1 ]
  run cs quarantine --dir "$T/plain-missing"
  [ "$status" -eq 2 ]
}

@test "classify: each signature to its narrow fix; an ordinary error is not retried" {
  c() { printf '%s\n' "$1" | cs classify; }
  run c 'error[E0460]: found possibly newer version of crate `serde` which `foo` depends on'
  [ "$status" -eq 0 ]
  [ "$output" = "e0460	corruption	cargo clean -p serde, retry once" ]
  run c 'error[E0786]: found invalid metadata files for crate `x`'
  [ "$status" -eq 0 ]
  [[ "$output" == e0786$'\t'corruption* ]]
  run c $'error: internal compiler error: encountered incremental compilation error\nthread panicked at compiler/rustc_incremental/src/persist/load.rs'
  [ "$status" -eq 0 ]
  [[ "$output" == ice-incremental$'\t'corruption* ]]
  run c 'error: failed to write bytecode to target/debug/deps/x.o'
  [ "$status" -eq 0 ]
  [[ "$output" == ice-incremental* ]]
  run c 'error: invalid template: "doc/static.files"'
  [ "$status" -eq 0 ]
  [[ "$output" == rustdoc$'\t'corruption* ]]
  run c "error[E0463]: can't find crate for \`core\`"
  [ "$status" -eq 3 ]
  [[ "$output" == e0463$'\t'other*"rustup target add"* ]]
  run c $'error[E0460]: found possibly newer\nerror: No space left on device (os error 28)'
  [ "$status" -eq 3 ]
  [[ "$output" == nospace* ]]
  run c '    Blocking waiting for file lock on build directory'
  [ "$status" -eq 3 ]
  [[ "$output" == lock* ]]
  run c 'error[E0308]: mismatched types'
  [ "$status" -eq 1 ]
  [[ "$output" == none$'\t'compile* ]]
  printf 'error[E0786]: found invalid metadata files\n' >"$T/log"
  run cs classify --file "$T/log"
  [ "$status" -eq 0 ]
  [[ "$output" == e0786* ]]
}

@test "sweep: removes old quarantined targets nobody works in, prunes incremental over the cap, reports the budget" {
  now=1700000000
  mkdir -p "$T/lane/target.quarantine-$((now - 90000))" "$T/lane/target.quarantine-$((now - 100))" \
    "$T/lane/target.quarantine-$((now - 99999))" "$T/lane/target/debug/incremental"
  head -c 2097152 /dev/zero >"$T/lane/target/debug/incremental/big"
  printf '9\t%s\n' "$T/lane/target.quarantine-$((now - 99999))" >"$T/spectra-cwds"
  ORCHESTRATE_NOW=$now run cs sweep --dir "$T/lane" --incremental-cap-mb 1
  [ "$status" -eq 0 ]
  [[ "$output" == *"	remove	$T/lane/target.quarantine-$((now - 90000))	"* ]]
  [[ "$output" == *"	keep	$T/lane/target.quarantine-$((now - 100))	quarantined under 24h ago"* ]]
  [[ "$output" == *"	keep	$T/lane/target.quarantine-$((now - 99999))	a process is working inside it"* ]]
  [[ "$output" == *"	prune	$T/lane/target/debug/incremental	2 MB over the 1 MB cap"* ]]
  [[ "$output" == *"	budget	$T/lane	targets "*" MB (du; clones share blocks), free "*" (df)"* ]]
  [ -d "$T/lane/target.quarantine-$((now - 90000))" ]
  [ -d "$T/lane/target/debug/incremental" ]
  ORCHESTRATE_NOW=$now run cs sweep --dir "$T/lane" --incremental-cap-mb 1 --apply
  [[ "$output" == *"	removed	$T/lane/target.quarantine-$((now - 90000))	"* ]]
  [[ "$output" == *"	pruned	$T/lane/target/debug/incremental	"* ]]
  [ ! -e "$T/lane/target.quarantine-$((now - 90000))" ]
  [ ! -e "$T/lane/target/debug/incremental" ]
  [ -d "$T/lane/target.quarantine-$((now - 99999))" ]
  [ -d "$T/lane/target.quarantine-$((now - 100))" ]
  SPECTRA_STUB_FAIL_OWNER=1 ORCHESTRATE_NOW=$now run cs sweep --dir "$T/lane" --apply
  [[ "$output" == *"	keep	$T/lane/target.quarantine-$((now - 99999))	cannot check processes"* ]]
  [ -d "$T/lane/target.quarantine-$((now - 99999))" ]
}

@test "sweep: never prunes incremental while a process works in the workspace, or when it cannot tell" {
  mkdir -p "$T/lane/target/debug/incremental" "$T/lane/target.quarantine-1"
  head -c 2097152 /dev/zero >"$T/lane/target/debug/incremental/big"
  printf '9\t%s\n' "$T/lane/target.quarantine-1" >"$T/spectra-cwds"
  run cs sweep --dir "$T/lane" --incremental-cap-mb 1 --older-than-hours 999999999 --apply
  [[ "$output" == *"	pruned	$T/lane/target/debug/incremental	"* ]]
  mkdir -p "$T/lane/target/debug/incremental"
  head -c 2097152 /dev/zero >"$T/lane/target/debug/incremental/big"
  printf '9\t%s\n' "$T/lane" >"$T/spectra-cwds"
  run cs sweep --dir "$T/lane" --incremental-cap-mb 1 --apply
  [[ "$output" == *"	keep	$T/lane/target/debug/incremental	2 MB over the 1 MB cap, but a process is working inside the workspace"* ]]
  [ -f "$T/lane/target/debug/incremental/big" ]
  : >"$T/spectra-cwds"
  SPECTRA_STUB_FAIL_OWNER=1 run cs sweep --dir "$T/lane" --incremental-cap-mb 1 --apply
  [[ "$output" == *"	keep	$T/lane/target/debug/incremental	"*"cannot check processes"* ]]
  [ -f "$T/lane/target/debug/incremental/big" ]
}

@test "baseline: a target name with a dot is stripped; a reused key's .done is touched so the prune keeps it" {
  printf '#!/bin/sh\n[ "$1" = metadata ] || exit 1\necho %s\n' \
    "'{\"packages\":[{\"name\":\"a\",\"source\":null,\"targets\":[{\"name\":\"a\"},{\"name\":\"a.v2\"}]}]}'" >"$T/bin/fake-cargo"
  cat >"$T/bin/dot-build" <<'STUB'
#!/bin/sh
d=$CARGO_TARGET_DIR/debug h=0123456789abcdef
mkdir -p "$d/deps" "$d/.fingerprint/a.v2-$h" "$d/.fingerprint/axv2-$h"
: >"$d/deps/a.v2-$h"; : >"$d/deps/axv2-$h"
STUB
  chmod +x "$T/bin/dot-build"
  run cs baseline --dir "$T/base" --repo r -- dot-build
  [ "$status" -eq 0 ]
  b=$(echo "$output" | awk -F'\t' '$2 == "built" { print $3 }')
  [ ! -e "$b/debug/deps/a.v2-0123456789abcdef" ]
  [ ! -e "$b/debug/.fingerprint/a.v2-0123456789abcdef" ]
  # The dot is literal, not any character.
  [ -e "$b/debug/deps/axv2-0123456789abcdef" ]
  touch -t 202001010000 "$b/.done"
  run cs baseline --dir "$T/base" --repo r -- dot-build
  [[ "$output" == *"reused	$b	"* ]]
  touch -t 202101010000 "$T/old"
  [ "$b/.done" -nt "$T/old" ]
}

# A gate command for recover: attempt N prints $T/out.N and exits with $T/rc.N (default 0).
recover_setup() {
  cat >"$T/bin/gate" <<'STUB'
#!/bin/sh
n=$(( $(cat "$BATS_TEST_TMPDIR/attempts" 2>/dev/null || echo 0) + 1 ))
echo "$n" >"$BATS_TEST_TMPDIR/attempts"
echo "cwd $PWD"
cat "$BATS_TEST_TMPDIR/out.$n" >&2 2>/dev/null
exit "$(cat "$BATS_TEST_TMPDIR/rc.$n" 2>/dev/null || echo 0)"
STUB
  chmod +x "$T/bin/gate"
  rm -f "$T/bin/cargo"
  printf '#!/bin/sh\necho "$PWD $*" >>"%s/cargo-calls"\n' "$T" >"$T/bin/cargo"
  chmod +x "$T/bin/cargo"
  mkdir -p "$T/lane/target/debug/incremental/x" "$T/lane/target/doc"
}

@test "recover: a passing gate runs once; an ordinary error is never retried" {
  recover_setup
  run cs recover --dir "$T/lane" -- gate
  [ "$status" -eq 0 ]
  [[ "$output" == *"cwd $T/lane"* ]]
  [ "$(cat "$T/attempts")" -eq 1 ]
  rm "$T/attempts"
  echo 'error[E0308]: mismatched types' >"$T/out.1"; echo 101 >"$T/rc.1"
  run cs recover --dir "$T/lane" -- gate
  [ "$status" -eq 101 ]
  [[ "$output" == *"error[E0308]"* ]]
  [[ "$output" == *"cargo-seed	no-retry	$T/lane	exit 101, none: "* ]]
  [ "$(cat "$T/attempts")" -eq 1 ]
  [ -d "$T/lane/target/debug/incremental" ]
  rm "$T/attempts"
  echo "error[E0463]: can't find crate for \`std\`" >"$T/out.1"
  run cs recover --dir "$T/lane" -- gate
  [ "$status" -eq 101 ]
  [[ "$output" == *"no-retry	$T/lane	exit 101, e0463: "* ]]
  [ "$(cat "$T/attempts")" -eq 1 ]
}

@test "recover: corruption gets the narrow fix and one retry" {
  recover_setup
  echo 'error[E0460]: found possibly newer version of crate `serde` which `foo` depends on' >"$T/out.1"; echo 101 >"$T/rc.1"
  run cs recover --dir "$T/lane" -- gate
  [ "$status" -eq 0 ]
  [[ "$output" == *"corruption	$T/lane	exit 101, e0460: "* ]]
  [[ "$output" == *"fixed	$T/lane	e0460: cargo clean -p serde"* ]]
  [[ "$output" == *"recovered	$T/lane	after the narrow fix for e0460"* ]]
  [ "$(cat "$T/cargo-calls")" = "$T/lane clean -p serde" ]
  [ "$(cat "$T/attempts")" -eq 2 ]
  [ -d "$T/lane/target" ]
  rm "$T/attempts"
  printf '%s\n' 'error: internal compiler error: encountered incremental compilation error' \
    'thread panicked at compiler/rustc_incremental/src/persist/load.rs' >"$T/out.1"
  run cs recover --dir "$T/lane" -- gate
  [ "$status" -eq 0 ]
  [[ "$output" == *"fixed	$T/lane	ice-incremental: deleted 1 incremental dir(s)"* ]]
  [ ! -e "$T/lane/target/debug/incremental" ]
  [ -d "$T/lane/target/doc" ]
  rm "$T/attempts"
  echo 'error: invalid template: "doc/static.files"' >"$T/out.1"
  run cs recover --dir "$T/lane" -- gate
  [ "$status" -eq 0 ]
  [[ "$output" == *"fixed	$T/lane	rustdoc: deleted 1 doc dir(s)"* ]]
  [ ! -e "$T/lane/target/doc" ]
}

@test "recover: when the narrow fix does not hold, quarantine, reseed and run once more" {
  baseline >/dev/null
  recover_setup
  e='error[E0786]: found invalid metadata files for crate `x`'
  echo "$e" >"$T/out.1"; echo 101 >"$T/rc.1"; echo "$e" >"$T/out.2"; echo 101 >"$T/rc.2"
  ORCHESTRATE_CARGO_SEED=1 ORCHESTRATE_NOW=1700000000 run cs recover --dir "$T/lane" --repo r -- gate
  [ "$status" -eq 0 ]
  [[ "$output" == *"fixed	$T/lane	e0786: cargo clean -p x"* ]]
  [[ "$output" == *"quarantined	$T/lane/target.quarantine-1700000000	e0786, the narrow fix did not hold"* ]]
  [[ "$output" == *"seeded	$T/lane	exact"* ]]
  [[ "$output" == *"recovered	$T/lane	after quarantine for e0786"* ]]
  [ "$(cat "$T/attempts")" -eq 3 ]
  [ -f "$T/lane/target/debug/deps/liba_b-0123456789abcdef.rlib" ]
  grep -q "quarantine	$T/lane	" "$T/state/cargo-seed/events.tsv"
  # It still fails after the quarantine: the last exit code, no fourth run.
  rm "$T/attempts"
  for n in 1 2 3; do echo "$e" >"$T/out.$n"; echo 101 >"$T/rc.$n"; done
  ORCHESTRATE_NOW=1700000100 run cs recover --dir "$T/lane" --repo r -- gate
  [ "$status" -eq 101 ]
  [[ "$output" == *"failed	$T/lane	exit 101 after quarantine for e0786"* ]]
  [ "$(cat "$T/attempts")" -eq 3 ]
  # A narrow fix that turns the failure into an ordinary error is not retried again.
  rm "$T/attempts"; mkdir -p "$T/lane/target"
  echo 'error[E0308]: mismatched types' >"$T/out.2"
  ORCHESTRATE_NOW=1700000200 run cs recover --dir "$T/lane" --repo r -- gate
  [ "$status" -eq 101 ]
  [[ "$output" == *"failed	$T/lane	exit 101 after the narrow fix for e0786, none: never retried again"* ]]
  [ "$(cat "$T/attempts")" -eq 2 ]
  [ -d "$T/lane/target" ]
}

@test "usage: one command, its own flags" {
  run cs
  [ "$status" -eq 2 ]
  run cs seed --dir a --dir b
  [ "$status" -eq 2 ]
  run cs seed -- cargo check
  [ "$status" -eq 2 ]
  run cs baseline --keep 0
  [ "$status" -eq 2 ]
  run cs quarantine
  [ "$status" -eq 2 ]
  run cs recover --dir .
  [ "$status" -eq 2 ]
}

@test "regression, real cargo: a seeded tree with old-mtime sources still compiles an edit" {
  real=""
  for c in "$HOME/.cargo/bin/cargo" /usr/local/cargo/bin/cargo /usr/bin/cargo /opt/homebrew/bin/cargo; do
    [ -x "$c" ] && { real=$c; break; }
  done
  [ -n "$real" ] || skip "no cargo on this host"
  rm "$T/bin/cargo"; ln -s "$real" "$T/bin/cargo"
  rustc_bin=$(dirname "$real")/rustc
  [ -x "$rustc_bin" ] || rustc_bin=rustc
  export RUSTC="$rustc_bin" CARGO_INCREMENTAL=0
  unset CARGO_TARGET_DIR
  r=$T/rs
  mkdir -p "$r/a/src" "$r/b/src"
  printf '[workspace]\nmembers = ["a", "b"]\nresolver = "2"\n' >"$r/Cargo.toml"
  printf '[package]\nname = "a"\nversion = "0.1.0"\nedition = "2021"\n' >"$r/a/Cargo.toml"
  echo 'pub fn f() -> u32 { 1 }' >"$r/a/src/lib.rs"
  printf '[package]\nname = "b"\nversion = "0.1.0"\nedition = "2021"\n[dependencies]\na = { path = "../a" }\n' >"$r/b/Cargo.toml"
  echo 'fn main() { println!("{}", a::f()); }' >"$r/b/src/main.rs"
  echo target >"$r/.gitignore"
  (cd "$r" && cargo generate-lockfile --offline -q) || skip "cargo cannot resolve offline here"
  git init -q "$r" && git -C "$r" add -A && git -C "$r" commit -qm init
  git clone -q "$r" "$T/rs-base" && git -C "$T/rs-base" checkout -q --detach
  git clone -q "$r" "$T/rs-lane"
  run cs baseline --dir "$T/rs-base" --repo rs -- cargo check --workspace --all-targets --offline -q
  [ "$status" -eq 0 ]
  [[ "$output" == *"	built	"* ]]
  # The lane's sources are older than every baseline artifact, as a cloned target's would be.
  find "$T/rs-lane" -exec touch -t 200001010000 {} +
  ORCHESTRATE_CARGO_SEED=1 run cs seed --dir "$T/rs-lane" --repo rs
  [[ "$output" == *"	seeded	$T/rs-lane	exact"* ]]
  echo 'compile_error!("the lane edit");' >>"$T/rs-lane/a/src/lib.rs"
  touch -t 200001010000 "$T/rs-lane/a/src/lib.rs"
  run bash -c 'cd "$1" && cargo check --workspace --offline 2>&1' _ "$T/rs-lane"
  [ "$status" -ne 0 ]
  [[ "$output" == *"the lane edit"* ]]
}
