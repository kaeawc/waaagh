#!/usr/bin/env bash
# Seed a new lane's cargo target from a main-branch baseline that holds dependency units only, and
# quarantine a corrupted target instead of `cargo clean` (#451).
#
# Usage: cargo-seed.sh key [--dir WORKSPACE]
#        cargo-seed.sh baseline [--dir CHECKOUT] [--repo NAME] [--workspace REL]... [--keep N] [-- CMD...]
#        cargo-seed.sh seed [--dir WORKTREE] [--repo NAME]
#        cargo-seed.sh classify [--file LOG]
#        cargo-seed.sh quarantine --dir WORKSPACE [--repo NAME] [--reason TEXT]
#        cargo-seed.sh sweep [--dir WORKTREE]... [--older-than-hours N] [--incremental-cap-mb N] [--apply]
#        cargo-seed.sh recover --dir WORKSPACE [--repo NAME] -- CMD...
# Why not a shared CARGO_TARGET_DIR: cargo serializes on the dir lock, workspace crates of different
# trees share a unit hash, and path-embedded outputs leak between trees. Why deps only: cargo judges
# a workspace (path) crate fresh by mtime, so a cloned target newer than the lane's sources marks an
# edited crate Fresh and skips compiling it. Registry and git units are judged by version, features
# and profile, so only they are carried.
#   key        prints the baseline key of a cargo workspace: <toolchain>-<inputs>, 12 hex each, the
#              toolchain part hashing `${RUSTC:-rustc} -vV` (run in the workspace), the inputs part
#              hashing that, Cargo.lock, every .cargo/config.toml and .cargo/config from the workspace
#              up to the checkout's top, the workspace Cargo.toml's [profile.*] sections, and
#              RUSTFLAGS, RUSTDOCFLAGS and CARGO_* (not CARGO_HOME, CARGO_TARGET_DIR, CARGO_BUILD_JOBS,
#              CARGO_INCREMENTAL, CARGO_TERM_*, nor what cargo sets for a build script)
#   baseline   builds each workspace of CHECKOUT (default .), which must be a clean, detached
#              checkout of the default branch kept for this (never a lane), into
#              <build root>/cargo-baseline/<repo>/<ws>/<key>/ (<ws>: the workspace's path, / as +,
#              the top as _root): CMD (default `heavy-build-slot.sh --label cargo-baseline -- cargo
#              check --workspace --all-targets`) runs in the workspace with CARGO_TARGET_DIR at
#              <key>.tmp-<pid>; then every profile dir keeps only deps, build and .fingerprint, the
#              entries of every path crate (`cargo metadata` packages with no source: each workspace
#              member, and a path dependency outside the workspace) are removed from those,
#              .done is written and the dir is renamed into place. A key that has a .done is reused,
#              not rebuilt, and its .done touched, so the prune counts it as new. After it, keys past --keep (default 2, newest .done kept) and the tmp
#              dirs of dead runs are removed. Run it nightly and when Cargo.lock or the toolchain
#              changes: the key changes with them.
#   seed       when ORCHESTRATE_CARGO_SEED=1 (else one off row), seeds each cargo workspace of
#              WORKTREE (default .), right after `git worktree add` and before any edit: runs the
#              worktree's scripts/worktree-init.sh instead when it is executable; otherwise each
#              workspace with no target/ gets deps, build and .fingerprint cloned from the baseline
#              of its key, else the newest baseline of the same toolchain. Clones are APFS clones on
#              macOS (cp -c), reflinks where the filesystem has them, else copies; never hard links:
#              cargo rewrites some files in place. Nothing is seeded into a tree that has changes or
#              a target/ already, or that git cannot read (a moved worktree).
#   classify   reads a failed cargo log (stdin or --file) and prints signature, class and the narrow
#              fix: e0460 and e0786 (cargo clean -p the crate), ice-incremental (delete that
#              incremental dir), rustdoc (delete target/*/doc) are corruption; e0463 (rustup target
#              add), nospace (prune incremental) and lock (report the holder) are not. Retry once
#              after the narrow fix; never retry an ordinary compile error.
#   quarantine only when the narrow fix also failed: renames WORKSPACE/target to
#              target.quarantine-<epoch>, records it in <state root>/cargo-seed/events.tsv, adds
#              target.quarantine-*/ to the checkout's info/exclude (so the tree stays clean and
#              `git add -A` never takes it), and seeds the workspace again when seeding is on; the
#              caller retries once.
#   recover    the gate wiring of classify and quarantine: runs CMD (a gate's cargo command, e.g.
#              `gate-slot.sh -- cargo test`) in WORKSPACE. When it fails with a corruption signature,
#              applies the narrow fix (cargo clean -p the crate, or deletes the incremental or doc
#              dirs) and runs CMD once more; when that also fails with a corruption signature,
#              quarantines target/ (above) and runs CMD a last time. An ordinary failure or a known
#              signature that is not corruption is never retried. Each step is a row on stderr;
#              CMD's output passes through on stdout, its stderr merged in. Exit: CMD's last code.
#   sweep      lists, and with --apply removes, each workspace's quarantined targets older than N
#              hours (default 24) that no process works inside (spectra, proc_cwds; when it cannot
#              answer nothing is removed), and target/*/incremental dirs over the cap (default
#              $ORCHESTRATE_CARGO_INCREMENTAL_CAP_MB or 3072) when no process works inside that
#              workspace (a running cargo would lose its incremental dir mid-build). Then a budget row: the size of the
#              targets (du; clones share blocks, so this overstates) and the free space df reports.
# Workspaces: ORCHESTRATE_CARGO_WORKSPACES (space-separated paths from the checkout's top), else every
# tracked Cargo.toml with a [workspace] table, and the top's Cargo.toml.
# Output (TSV): cargo-seed  VERDICT  PATH  DETAIL   (key prints the key alone; classify its own row)
# Exit: 0 | 1 a build, seed or quarantine failed, or classify found no signature | 3 classify found a
#       known signature that is not corruption | 2 usage
set -euo pipefail
# This script's directory with no subshell or dirname process: every script start pays for it (#112).
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
# shellcheck source=_lib.sh
source "$here/_lib.sh"
# shellcheck source=_build_dirs.sh
source "$here/_build_dirs.sh"

die() { echo "cargo-seed.sh: $*" >&2; exit 2; }
row() { printf 'cargo-seed\t%s\t%s\t%s\n' "$1" "$2" "${3:-}"; }

cmd=""
case "${1:-}" in
  -h | --help) orch_usage; exit 0 ;;
  key | baseline | seed | classify | quarantine | sweep | recover) cmd=$1; shift ;;
  "") die "usage: cargo-seed.sh key|baseline|seed|classify|quarantine|sweep|recover [options]" ;;
  *) die "unknown command: $1 (key|baseline|seed|classify|quarantine|sweep|recover)" ;;
esac

dirs=() repo="" keep=2 file="" reason="" hours=24 cap_mb=${ORCHESTRATE_CARGO_INCREMENTAL_CAP_MB:-3072} apply=no
workspaces=() build_cmd=()
while (($#)); do
  case "$1" in
    --dir | --repo | --workspace | --keep | --file | --reason | --older-than-hours | --incremental-cap-mb)
      [[ $# -ge 2 ]] || die "$1 needs a value" ;;
  esac
  case "$1" in
    -h | --help) orch_usage; exit 0 ;;
    --dir) dirs+=("$2"); shift 2 ;;
    --repo) repo=$2; shift 2 ;;
    --workspace) workspaces+=("$2"); shift 2 ;;
    --keep) keep=$2; shift 2 ;;
    --file) file=$2; shift 2 ;;
    --reason) reason=$2; shift 2 ;;
    --older-than-hours) hours=$2; shift 2 ;;
    --incremental-cap-mb) cap_mb=$2; shift 2 ;;
    --apply) apply=yes; shift ;;
    --) shift; build_cmd=("$@"); break ;;
    *) die "unknown argument: $1" ;;
  esac
done
[[ "$keep" =~ ^[1-9][0-9]*$ ]] || die "--keep needs a positive number"
[[ "$hours" =~ ^[0-9]+$ ]] || die "--older-than-hours needs a number"
[[ "$cap_mb" =~ ^[0-9]+$ ]] || die "--incremental-cap-mb needs a number"
((${#build_cmd[@]} == 0)) || [[ "$cmd" == baseline || "$cmd" == recover ]] || die "only baseline and recover take a command after --"
((${#dirs[@]} <= 1)) || [[ "$cmd" == sweep ]] || die "only sweep takes more than one --dir"
[[ "$cmd" != quarantine || ${#dirs[@]} -eq 1 ]] || die "quarantine needs --dir WORKSPACE"
[[ "$cmd" != recover || ${#build_cmd[@]} -gt 0 ]] || die "recover needs -- CMD..."
((${#dirs[@]})) || dirs=(.)

sha() { if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi | cut -c1-12; }

# top_of DIR: the checkout's top, resolved; fails outside git.
top_of() { local t; t=$(git -C "$1" rev-parse --show-toplevel 2>/dev/null) && [[ -n "$t" ]] && (cd "$t" && pwd -P); }

# repo_name TOP: --repo, else the origin's repository name, else the checkout's directory name.
repo_name() {
  local url
  if [[ -n "$repo" ]]; then echo "$repo"; return; fi
  url=$(git -C "$1" remote get-url origin 2>/dev/null || true)
  url=${url%.git}; url=${url%/}
  if [[ -n "$url" ]]; then echo "${url##*[/:]}"; else echo "${1##*/}"; fi
}

# ws_list TOP: the cargo workspaces of the checkout, as paths from its top (. for the top).
ws_list() {
  local f d
  if [[ -n "${ORCHESTRATE_CARGO_WORKSPACES:-}" ]]; then
    for d in $ORCHESTRATE_CARGO_WORKSPACES; do echo "$d"; done
    return
  fi
  [[ ! -f "$1/Cargo.toml" ]] || echo .
  git -C "$1" ls-files -- '*/Cargo.toml' 2>/dev/null | while IFS= read -r f; do
    grep -q '^[[:space:]]*\[workspace\]' "$1/$f" 2>/dev/null && echo "${f%/Cargo.toml}"
  done
  return 0
}

# ws_name REL: the workspace's segment in the baseline layout.
ws_name() { if [[ "$1" == . ]]; then echo _root; else printf '%s\n' "${1//\//+}"; fi; }

baseline_root() { echo "$(build_root)/cargo-baseline"; }

# ws_key WS TOP: the baseline key of the workspace at WS (see the header).
ws_key() {
  local ws=$1 top=$2 v d f
  v=$(cd "$ws" && "${RUSTC:-rustc}" -vV 2>/dev/null) || { echo "cargo-seed.sh: ${RUSTC:-rustc} -vV failed in $ws" >&2; return 1; }
  {
    printf 'rustc\n%s\n' "$v"
    printf 'lock\n'; cat "$ws/Cargo.lock" 2>/dev/null || true
    d=$ws
    while :; do
      for f in "$d/.cargo/config.toml" "$d/.cargo/config"; do
        [[ ! -f "$f" ]] || { printf 'config %s\n' "${f#"$top"}"; cat "$f"; }
      done
      [[ "$d" != "$top" && "$d" == "$top"/* ]] || break
      d=${d%/*}
    done
    printf 'profiles\n'
    awk '/^[[:space:]]*\[/ { p = ($0 ~ /^[[:space:]]*\[profile[].]/) } p' "$ws/Cargo.toml" 2>/dev/null || true
    printf 'env\n'
    env | LC_ALL=C sort | grep -E '^(RUSTFLAGS|RUSTDOCFLAGS|CARGO_[A-Z0-9_]+)=' |
      grep -vE '^CARGO_(HOME|TARGET_DIR|BUILD_JOBS|INCREMENTAL|TERM_[A-Z0-9_]*|MAKEFLAGS|MANIFEST_[A-Z0-9_]*|PKG_[A-Z0-9_]*|CRATE_NAME|BIN_[A-Z0-9_]*|PRIMARY_PACKAGE|ENCODED_RUSTFLAGS|CFG_[A-Z0-9_]*|FEATURE_[A-Z0-9_]*)=' || true
  } >"$work/key-input"
  printf '%s-%s\n' "$(printf '%s\n' "$v" | sha)" "$(sha <"$work/key-input")"
}

# profile_dirs TARGET: the profile dirs (holding .fingerprint) under TARGET, relative, one per line.
profile_dirs() {
  local d
  for d in "$1"/*/.fingerprint "$1"/*/*/.fingerprint; do
    [[ -d "$d" ]] || continue
    d=${d%/.fingerprint}; echo "${d#"$1"/}"
  done
}

# clone SRC DST: a copy-on-write copy where the filesystem allows it, never a hard link.
clone() {
  if [[ "$(uname -s)" == Darwin ]]; then
    cp -c -R -p "$1" "$2" 2>/dev/null || { rm -rf "$2"; cp -R -p "$1" "$2"; }
  else
    cp -R -p --reflink=auto "$1" "$2" 2>/dev/null || { rm -rf "$2"; cp -R -p "$1" "$2"; }
  fi
}

# strip TARGET MEMBERS_FILE: keep deps, build and .fingerprint in each profile dir, minus the entries
# of the workspace members named in MEMBERS_FILE (package and target names, one per line).
strip_target() {
  local t=$1 p e b re="" n
  while IFS= read -r n; do
    [[ "$n" =~ ^[A-Za-z0-9_.-]+$ ]] || continue
    n=${n//./[.]}
    re+="|$n|${n//-/_}"
  done <"$2"
  re="^(lib)?(${re#|})-[0-9a-f]{16}([.].*)?$"
  while IFS= read -r p; do
    for e in "$t/$p"/* "$t/$p"/.[!.]*; do
      [[ -e "$e" || -L "$e" ]] || continue
      case "${e##*/}" in deps | build | .fingerprint) ;; *) rm -rf "$e" ;; esac
    done
    [[ "$re" != '^(lib)?()-'* ]] || continue
    for e in "$t/$p"/deps/* "$t/$p"/build/* "$t/$p"/.fingerprint/*; do
      [[ -e "$e" || -L "$e" ]] || continue
      b=${e##*/}
      [[ ! "$b" =~ $re ]] || rm -rf "$e"
    done
  done < <(profile_dirs "$t")
  # Doc output at the top of the target (target/doc) is not a profile dir.
  rm -rf "$t/doc"
}

# pick_baseline DIR KEY: sets PICKED to the baseline dir for KEY under DIR (<repo>/<ws>), else the
# newest of KEY's toolchain, and PICKED_HOW to exact or toolchain; fails when there is none.
PICKED="" PICKED_HOW=""
pick_baseline() {
  local d=$1 key=$2 best="" c
  PICKED=$d/$key PICKED_HOW=exact
  [[ ! -f "$d/$key/.done" ]] || return 0
  PICKED_HOW=toolchain
  for c in "$d/${key%%-*}"-*/.done; do
    [[ -f "$c" ]] || continue
    [[ -n "$best" && ! "$c" -nt "$best" ]] || best=$c
  done
  [[ -n "$best" ]] || return 1
  PICKED=${best%/.done}
}

# seed_ws WS TOP REPO: seed WS/target; prints the row; returns 1 on a failed copy.
seed_ws() {
  local ws=$1 top=$2 name=$3 rel key src tmp p s
  rel=${ws#"$top"}; rel=${rel#/}; [[ -n "$rel" ]] || rel=.
  if [[ -e "$ws/target" || -L "$ws/target" ]]; then row skip "$ws" "target/ exists: never seeded over"; return 0; fi
  [[ -f "$ws/Cargo.toml" ]] || { row skip "$ws" "no Cargo.toml"; return 0; }
  key=$(ws_key "$ws" "$top") || { row skip "$ws" "no key: rustc did not answer"; return 0; }
  pick_baseline "$(baseline_root)/$name/$(ws_name "$rel")" "$key" || { row missing "$ws" "no baseline for $key"; return 0; }
  src=$PICKED
  tmp=$ws/target.seed-tmp-$$
  rm -rf "$tmp"
  while IFS= read -r p; do
    mkdir -p "$tmp/$p"
    for s in deps build .fingerprint; do
      [[ ! -d "$src/$p/$s" ]] || clone "$src/$p/$s" "$tmp/$p/$s" || { rm -rf "$tmp"; row failed "$ws" "copy from $src failed"; return 1; }
    done
  done < <(profile_dirs "$src")
  mkdir -p "$tmp"
  printf 'key\t%s\nbaseline\t%s\nseeded_at\t%s\n' "$key" "$src" "$(orch_iso "$(orch_now)")" >"$tmp/.cargo-seed"
  if [[ -e "$ws/target" ]] || ! mv "$tmp" "$ws/target" 2>/dev/null; then
    rm -rf "$tmp"; row skip "$ws" "target/ appeared meanwhile: never seeded over"; return 0
  fi
  row seeded "$ws" "$PICKED_HOW ${src##*/}"
}

# quarantine_ws WS REASON: rename WS/target to target.quarantine-<epoch>, record it, keep it out of
# git, reseed when seeding is on; prints the rows; returns 1 when there was nothing to rename or a
# step failed.
quarantine_ws() {
  local ws=$1 why=$2 now q events excl top
  [[ -d "$ws/target" ]] || { row skip "$ws" "no target/ to quarantine"; return 1; }
  now=$(orch_now)
  q=$ws/target.quarantine-$now
  [[ ! -e "$q" ]] || q=$q-$$
  mv "$ws/target" "$q" || { row failed "$ws" "could not rename target/"; return 1; }
  events=$(orch_state_root)/cargo-seed/events.tsv
  mkdir -p "${events%/*}"
  printf '%s\tquarantine\t%s\t%s\t%s\n' "$(orch_iso "$now")" "$ws" "$q" "$why" >>"$events"
  # A quarantined target is not matched by the usual target/ ignore rule: without this it shows
  # as untracked (git add -A would take it, and the next seed would see a changed tree).
  if excl=$(git -C "$ws" rev-parse --path-format=absolute --git-path info/exclude 2>/dev/null) && [[ -n "$excl" ]]; then
    if ! grep -qxF 'target.quarantine-*/' "$excl" 2>/dev/null; then
      mkdir -p "${excl%/*}" && printf '%s\n' 'target.quarantine-*/' >>"$excl" || true
    fi
  fi
  row quarantined "$q" "$why"
  if [[ "${ORCHESTRATE_CARGO_SEED:-}" == 1 ]]; then
    top=$(top_of "$ws") || top=$ws
    seed_ws "$ws" "$top" "$(repo_name "$top")" || return 1
  fi
}

# narrow_fix WS SIG LOG: the narrowest fix for a corruption signature; prints its row on stderr;
# returns 1 when there is none to apply (the crate cannot be named), so the caller quarantines.
narrow_fix() {
  local ws=$1 sig=$2 log=$3 crate d n=0
  case "$sig" in
    e0460 | e0786)
      crate=$(grep -Eo 'crate `[^`]+`' "$log" | head -n 1 | sed -E 's/.*`([^`]+)`/\1/' || true)
      [[ -n "$crate" ]] || { row "no-fix" "$ws" "$sig names no crate" >&2; return 1; }
      if (cd "$ws" && cargo clean -p "$crate") >&2; then row fixed "$ws" "$sig: cargo clean -p $crate" >&2; return 0; fi
      row "no-fix" "$ws" "$sig: cargo clean -p $crate failed" >&2; return 1 ;;
    ice-incremental)
      for d in "$ws"/target/*/incremental "$ws"/target/*/*/incremental; do
        [[ -d "$d" ]] || continue
        rm -rf "$d"; n=$((n + 1))
      done
      row fixed "$ws" "$sig: deleted $n incremental dir(s)" >&2 ;;
    rustdoc)
      for d in "$ws"/target/doc "$ws"/target/*/doc; do
        [[ -d "$d" ]] || continue
        rm -rf "$d"; n=$((n + 1))
      done
      row fixed "$ws" "$sig: deleted $n doc dir(s)" >&2 ;;
    *) row "no-fix" "$ws" "$sig has no narrow fix" >&2; return 1 ;;
  esac
}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

case "$cmd" in
  key)
    top=$(top_of "${dirs[0]}") || top=$(cd "${dirs[0]}" && pwd -P) || die "no such directory: ${dirs[0]}"
    ws=$(cd "${dirs[0]}" && pwd -P)
    ws_key "$ws" "$top" || exit 1
    ;;

  baseline)
    top=$(top_of "${dirs[0]}") || die "not a git checkout: ${dirs[0]}"
    if git -C "$top" symbolic-ref -q HEAD >/dev/null; then
      die "baseline needs a dedicated detached checkout of the default branch, not a branch: $top"
    fi
    [[ -z "$(git -C "$top" status --porcelain --untracked-files=no)" ]] || die "baseline checkout has changes: $top"
    command -v jq >/dev/null || die "jq is required"
    ((${#build_cmd[@]})) || build_cmd=("$here/heavy-build-slot.sh" --label cargo-baseline -- cargo check --workspace --all-targets)
    name=$(repo_name "$top")
    ((${#workspaces[@]})) || while IFS= read -r w; do workspaces+=("$w"); done < <(ws_list "$top")
    ((${#workspaces[@]})) || { row none "$top" "no cargo workspace"; exit 0; }
    head_sha=$(git -C "$top" rev-parse HEAD)
    rc=0
    for rel in "${workspaces[@]}"; do
      ws=$top; [[ "$rel" == . ]] || ws=$top/$rel
      parent=$(baseline_root)/$name/$(ws_name "$rel")
      key=$(ws_key "$ws" "$top") || { row failed "$ws" "no key: rustc did not answer"; rc=1; continue; }
      dest=$parent/$key
      if [[ -f "$dest/.done" ]]; then touch "$dest/.done"; row reused "$dest" "$key"
      else
        mkdir -p "$parent"
        tmp=$dest.tmp-$$
        rm -rf "$tmp"
        if ! (cd "$ws" && CARGO_TARGET_DIR=$tmp "${build_cmd[@]}") >&2; then
          rm -rf "$tmp"; row failed "$ws" "build failed: ${build_cmd[*]}"; rc=1; continue
        fi
        if ! cargo metadata --format-version 1 --offline --manifest-path "$ws/Cargo.toml" 2>/dev/null |
          jq -r '.packages[] | select(.source == null) | .name, .targets[].name' >"$work/members" || [[ ! -s "$work/members" ]]; then
          rm -rf "$tmp"; row failed "$ws" "cargo metadata failed: path crates unknown, nothing kept"; rc=1; continue
        fi
        strip_target "$tmp" "$work/members"
        printf 'key\t%s\nhead\t%s\nworkspace\t%s\nbuilt_at\t%s\n' "$key" "$head_sha" "$rel" "$(orch_iso "$(orch_now)")" >"$tmp/.done"
        if [[ -e "$dest" ]] || ! mv "$tmp" "$dest" 2>/dev/null; then rm -rf "$tmp"; row reused "$dest" "$key (built meanwhile)"
        else row built "$dest" "$key"; fi
      fi
      # Keep the newest --keep keys; drop the tmp dirs of runs that are gone.
      n=0
      while IFS= read -r d; do
        n=$((n + 1))
        ((n > keep)) || continue
        rm -rf "$d"; row pruned "$d" "past --keep $keep"
      done < <(for f in "$parent"/*/.done; do [[ -f "$f" ]] && printf '%s\t%s\n' "$(stat -c %Y "$f" 2>/dev/null || stat -f %m "$f")" "${f%/.done}"; done | LC_ALL=C sort -rn | cut -f2-)
      for d in "$parent"/*.tmp-*; do
        [[ -d "$d" ]] || continue
        pid=${d##*.tmp-}
        [[ "$pid" =~ ^[0-9]+$ ]] && ! kill -0 "$pid" 2>/dev/null || continue
        rm -rf "$d"; row pruned "$d" "partial build of a run that is gone"
      done
    done
    exit "$rc"
    ;;

  seed)
    if [[ "${ORCHESTRATE_CARGO_SEED:-}" != 1 ]]; then row off "${dirs[0]}" "ORCHESTRATE_CARGO_SEED is not 1"; exit 0; fi
    top=$(top_of "${dirs[0]}") || { row skip "${dirs[0]}" "git cannot read this tree (moved?): not seeded"; exit 0; }
    if [[ -x "$top/scripts/worktree-init.sh" ]]; then
      rc=0
      (cd "$top" && ./scripts/worktree-init.sh) >&2 || rc=$?
      row delegated "$top" "scripts/worktree-init.sh exit $rc"
      exit "$rc"
    fi
    if [[ -n "$(git -C "$top" status --porcelain 2>/dev/null)" ]]; then
      row skip "$top" "the tree has changes: seed only a fresh worktree"; exit 0
    fi
    name=$(repo_name "$top")
    rc=0 any=no
    while IFS= read -r rel; do
      any=yes
      ws=$top; [[ "$rel" == . ]] || ws=$top/$rel
      seed_ws "$ws" "$top" "$name" || rc=1
    done < <(ws_list "$top")
    [[ "$any" == yes ]] || row none "$top" "no cargo workspace"
    exit "$rc"
    ;;

  classify)
    if [[ -n "$file" ]]; then [[ -r "$file" ]] || die "cannot read $file"; cat "$file" >"$work/log"; else cat >"$work/log"; fi
    has() { grep -Eiq -- "$1" "$work/log"; }
    crate=$(grep -Eo 'version of crate `[^`]+`' "$work/log" | head -n 1 | sed -E 's/.*`([^`]+)`/\1/' || true)
    if has 'No space left on device'; then
      printf 'nospace\tother\tprune target/*/incremental and stale triples, report; retrying unchanged is pointless\n'; exit 3
    elif has "error\\[E0463\\].*(core|std)|can't find crate for .(core|std)."; then
      printf 'e0463\tother\tnot corruption: a missing rustup target; rustup target add, never clean\n'; exit 3
    elif has 'error\[E0460\]|found possibly newer version of crate'; then
      printf 'e0460\tcorruption\tcargo clean -p %s, retry once\n' "${crate:-<crate>}"; exit 0
    elif has 'error\[E0786\]|found invalid metadata files'; then
      printf 'e0786\tcorruption\tcargo clean -p <the crate named>, retry once\n'; exit 0
    elif has 'failed to write bytecode' || { has 'internal compiler error|panicked at' && has 'rustc_incremental|dep[ _-]?graph|incremental compilation'; }; then
      printf 'ice-incremental\tcorruption\tdelete target/<triple>/<profile>/incremental (that crate'"'"'s dirs), retry once\n'; exit 0
    elif has 'invalid template|failed to create or modify .*/doc/'; then
      printf 'rustdoc\tcorruption\tdelete target/*/doc, retry once\n'; exit 0
    elif has 'Blocking waiting for file lock'; then
      printf 'lock\tother\treport the holder; never delete the lock\n'; exit 3
    fi
    printf 'none\tcompile\tno corruption signature: an ordinary failure, never retried\n'
    exit 1
    ;;

  quarantine)
    ws=$(cd "${dirs[0]}" 2>/dev/null && pwd -P) || die "no such directory: ${dirs[0]}"
    quarantine_ws "$ws" "${reason:-corruption after the narrow fix}" || exit 1
    ;;

  recover)
    ws=$(cd "${dirs[0]}" 2>/dev/null && pwd -P) || die "no such directory: ${dirs[0]}"
    # attempt: run CMD in WORKSPACE, its output (stderr merged) passing through and kept for classify.
    attempt() {
      local rc
      (cd "$ws" && "${build_cmd[@]}") 2>&1 | tee "$work/log"
      rc=${PIPESTATUS[0]}
      return "$rc"
    }
    # corrupt: sets SIG and FIX from classify of the last log; returns 0 for a corruption signature.
    SIG="" FIX=""
    corrupt() {
      local line c=0
      line=$("$here/cargo-seed.sh" classify --file "$work/log") || c=$?
      SIG=${line%%$'\t'*} FIX=${line##*$'\t'}
      return "$c"
    }
    rc=0
    attempt || rc=$?
    ((rc != 0)) || exit 0
    if ! corrupt; then row "no-retry" "$ws" "exit $rc, $SIG: $FIX" >&2; exit "$rc"; fi
    row corruption "$ws" "exit $rc, $SIG: $FIX" >&2
    first=$SIG
    if narrow_fix "$ws" "$SIG" "$work/log"; then
      rc=0
      attempt || rc=$?
      if ((rc == 0)); then row recovered "$ws" "after the narrow fix for $first" >&2; exit 0; fi
      if ! corrupt; then row failed "$ws" "exit $rc after the narrow fix for $first, $SIG: never retried again" >&2; exit "$rc"; fi
    fi
    quarantine_ws "$ws" "$first, the narrow fix did not hold" >&2 || exit "$rc"
    rc=0
    attempt || rc=$?
    if ((rc == 0)); then row recovered "$ws" "after quarantine for $first" >&2
    else row failed "$ws" "exit $rc after quarantine for $first" >&2; fi
    exit "$rc"
    ;;

  sweep)
    now=$(orch_now) cap_kb=$((cap_mb * 1024)) total_kb=0 last=""
    for wt in "${dirs[@]}"; do
      top=$(top_of "$wt") || top=$(cd "$wt" 2>/dev/null && pwd -P) || { echo "cargo-seed.sh: no such directory: $wt" >&2; continue; }
      last=$top
      while IFS= read -r rel; do
        ws=$top; [[ "$rel" == . ]] || ws=$top/$rel
        for q in "$ws"/target.quarantine-*; do
          [[ -d "$q" ]] || continue
          ts=${q##*/target.quarantine-}; ts=${ts%%-*}
          [[ "$ts" =~ ^[0-9]+$ ]] || continue
          if ((now - ts < hours * 3600)); then row keep "$q" "quarantined under ${hours}h ago"; continue; fi
          if ! inside=$(proc_cwds "$q"); then row keep "$q" "cannot check processes: spectra owner --under failed"; continue; fi
          if [[ -n "$inside" ]]; then row keep "$q" "a process is working inside it"; continue; fi
          if [[ "$apply" == yes ]]; then rm -rf "$q"; row removed "$q" "quarantined over ${hours}h ago"
          else row remove "$q" "quarantined over ${hours}h ago"; fi
        done
        [[ -d "$ws/target" ]] || continue
        busy=""
        # A process inside a quarantined target does not use target/; any other one in the
        # workspace may be a cargo build.
        if ! inside=$(proc_cwds "$ws"); then busy="cannot check processes: spectra owner --under failed"
        elif [[ -n "$(printf '%s\n' "$inside" | grep -v '/target[.]quarantine-' || true)" ]]; then busy="a process is working inside the workspace"; fi
        for inc in "$ws"/target/*/incremental "$ws"/target/*/*/incremental; do
          [[ -d "$inc" ]] || continue
          kb=$(du -sk "$inc" 2>/dev/null | cut -f1) || kb=0
          ((kb > cap_kb)) || continue
          if [[ -n "$busy" ]]; then row keep "$inc" "$((kb / 1024)) MB over the ${cap_mb} MB cap, but $busy"; continue; fi
          if [[ "$apply" == yes ]]; then rm -rf "$inc"; row pruned "$inc" "$((kb / 1024)) MB over the ${cap_mb} MB cap"
          else row prune "$inc" "$((kb / 1024)) MB over the ${cap_mb} MB cap"; fi
        done
        kb=$(du -sk "$ws/target" 2>/dev/null | cut -f1) || kb=0
        total_kb=$((total_kb + kb))
      done < <(ws_list "$top")
    done
    free_kb=""
    [[ -z "$last" ]] || free_kb=$(df -Pk "$last" 2>/dev/null | awk 'NR == 2 { print $4 }') || true
    row budget "${last:-.}" "targets $((total_kb / 1024)) MB (du; clones share blocks), free ${free_kb:+$((free_kb / 1024)) MB}${free_kb:-unknown} (df)"
    ;;
esac
