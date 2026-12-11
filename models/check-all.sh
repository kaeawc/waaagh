#!/usr/bin/env bash
# Check every TLC configuration under models/ against models/expected.tsv (#487).
# Usage: check-all.sh [--tier ci|all] [--timeout SECONDS] [--root DIR] [--dir D] [--max-seconds N]
#   --tier ci      the configurations whose tier is `ci` (default)
#   --tier all     also the `slow` ones (a manual or occasional run)
#   --timeout N    seconds one configuration may run before it is killed and counted as a
#                  failure (default 600)
#   --root DIR     the repository root holding models/ (default: the one this script is in)
#   --dir D        only the configurations under one model directory (`hold-lock` or
#                  `models/hold-lock`); the whole table is still checked. No row there: exit 2
#   --max-seconds N  only the rows whose measured seconds are at most N; the others print a
#                  `skip` line ending in their path, are counted as skipped and do not fail the
#                  run (dev/pre-push.sh leaves them to CI, #642)
# expected.tsv: one row per .cfg, tab separated: path relative to the root, `pass` or `violation`,
# `ci` or `slow`, the invariant or property a `violation` row must violate (`-` for a `pass` row),
# the seconds one check took when measured (a whole number), a note. Lines starting with # and blank lines are skipped. A .cfg with no row, a row with no
# .cfg, a repeated row or a malformed row is an error: nothing is run. A `violation` row passes
# only when TLC's output says `Invariant X is violated` (or `... property X is violated`) for
# that X; a different one (TypeOK included) is a mismatch.
# Env: MODELS_CHECK_CMD  the checker, called as `CMD /abs/path/to.cfg` (default models/mkdir-lock/
#      check.sh, which needs java and TLA2TOOLS); its exit code is 0 no violation, 1 a violation
#      found, 2 TLC could not run. Tests stub it.
# Exit: 0 every run matched | 1 a mismatch, a TLC failure, a timeout or a table/cfg mismatch | 2 usage
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/.." && pwd)
tier=ci timeout=600 only="" max_seconds=""
while (($#)); do
  case "$1" in
    --tier) tier=${2:-}; shift 2 ;;
    --timeout) timeout=${2:-}; shift 2 ;;
    --root) root=${2:-}; shift 2 ;;
    --dir) only=${2:-}; shift 2 ;;
    --max-seconds) max_seconds=${2:-}; shift 2 ;;
    -h | --help) awk 'NR == 1 { next } /^#/ { print; next } { exit }' "$0"; exit 0 ;;
    *) echo "check-all.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done
[[ "$tier" == ci || "$tier" == all ]] || { echo "check-all.sh: --tier is ci or all" >&2; exit 2; }
[[ "$timeout" =~ ^[1-9][0-9]*$ ]] || { echo "check-all.sh: --timeout needs a positive number of seconds" >&2; exit 2; }
[[ -z "$max_seconds" || "$max_seconds" =~ ^[0-9]+$ ]] || { echo "check-all.sh: --max-seconds needs a whole number of seconds" >&2; exit 2; }
if [[ -n "$only" ]]; then
  only=${only%/}; only=models/${only#models/}
  [[ "$only" =~ ^models/[A-Za-z0-9._-]+$ ]] || { echo "check-all.sh: --dir names one model directory, such as hold-lock" >&2; exit 2; }
fi
[[ -d "$root/models" ]] || { echo "check-all.sh: no models/ under $root" >&2; exit 2; }
root=$(cd "$root" && pwd)
table=$root/models/expected.tsv
[[ -r "$table" ]] || { echo "check-all.sh: no $table" >&2; exit 2; }
checker=${MODELS_CHECK_CMD:-$here/mkdir-lock/check.sh}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# Table rows: path, expected, tier, invariant, seconds, note. Every problem is reported before failing.
errors=0
rows=()
declare -A seen=()
lineno=0
while IFS=$'\t' read -r path expected rtier rinv rsecs _note || [[ -n "${path:-}" ]]; do
  lineno=$((lineno + 1))
  [[ -z "${path//[[:space:]]/}" || "$path" == \#* ]] && continue
  if [[ "$expected" != pass && "$expected" != violation ]] || [[ "$rtier" != ci && "$rtier" != slow ]]; then
    echo "check-all.sh: expected.tsv line $lineno: need path, pass|violation, ci|slow, invariant: $path" >&2
    errors=$((errors + 1)); continue
  fi
  if [[ "$expected" == pass && "${rinv:-}" != "-" ]] || [[ "$expected" == violation && ( -z "${rinv:-}" || "$rinv" == "-" || "$rinv" == TypeOK || ! "$rinv" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ) ]]; then
    echo "check-all.sh: expected.tsv line $lineno: the invariant column is - for pass and a name (not TypeOK) for violation: $path" >&2
    errors=$((errors + 1)); continue
  fi
  if [[ ! "${rsecs:-}" =~ ^[0-9]+$ ]]; then
    echo "check-all.sh: expected.tsv line $lineno: the seconds column is the measured seconds, a whole number: $path" >&2
    errors=$((errors + 1)); continue
  fi
  if [[ -n "${seen[$path]:-}" ]]; then
    echo "check-all.sh: expected.tsv line $lineno: $path has two rows" >&2
    errors=$((errors + 1)); continue
  fi
  seen[$path]=1
  rows+=("$path"$'\t'"$expected"$'\t'"$rtier"$'\t'"$rinv"$'\t'"$rsecs")
done <"$table"

(cd "$root" && find models -name '*.cfg' | LC_ALL=C sort) >"$work/cfgs"
while IFS= read -r cfg; do
  [[ -n "${seen[$cfg]:-}" ]] || { echo "check-all.sh: $cfg has no row in models/expected.tsv" >&2; errors=$((errors + 1)); }
done <"$work/cfgs"
for path in "${!seen[@]}"; do
  [[ -f "$root/$path" ]] || { echo "check-all.sh: models/expected.tsv names $path, which does not exist" >&2; errors=$((errors + 1)); }
done
if ((errors)); then
  echo "check-all.sh: $errors problem(s) in the table or the configurations; nothing run" >&2
  exit 1
fi
if [[ -n "$only" ]] && ! printf '%s\n' "${rows[@]}" | awk -v d="$only/" 'index($0, d) == 1 { f = 1 } END { exit !f }'; then
  echo "check-all.sh: no configuration under $only/ in models/expected.tsv" >&2
  exit 2
fi

# Run one config in its own process group under the time limit; sets rc, and timed_out=1 on a kill.
run_one() {
  local cfg=$1 pid start=$SECONDS
  rc=0 timed_out=0
  set -m
  "$checker" "$cfg" >"$work/out" 2>&1 &
  pid=$!
  set +m
  while kill -0 "$pid" 2>/dev/null; do
    if ((SECONDS - start >= timeout)); then
      timed_out=1
      kill -TERM -- "-$pid" 2>/dev/null || true
      sleep 1
      kill -KILL -- "-$pid" 2>/dev/null || true
      break
    fi
    sleep 0.2
  done
  wait "$pid" 2>/dev/null || rc=$?
}

ran=0 ok=0 bad=0 skipped=0
t0=$SECONDS
for row in "${rows[@]}"; do
  IFS=$'\t' read -r path expected rtier rinv rsecs <<<"$row"
  [[ "$tier" == all || "$rtier" == ci ]] || continue
  [[ -z "$only" || "$path" == "$only"/* ]] || continue
  if [[ -n "$max_seconds" ]] && ((rsecs > max_seconds)); then
    skipped=$((skipped + 1))
    printf 'skip %4ss %-9s %-4s %s\n' "$rsecs" "$expected" "$rtier" "$path"
    continue
  fi
  ran=$((ran + 1))
  s=$SECONDS
  run_one "$root/$path"
  secs=$((SECONDS - s))
  want=0
  [[ "$expected" == violation ]] && want=1
  if ((timed_out)); then
    verdict="FAIL timeout after ${timeout}s"
  elif ((rc == 2)); then
    verdict="FAIL TLC could not run (exit 2)"
  elif ((rc != want)); then
    verdict="FAIL expected $expected, checker exited $rc"
  elif [[ "$expected" == violation ]] && ! grep -Eq "(Invariant|[Pp]roperty) $rinv is violated" "$work/out"; then
    got=$(grep -m1 -E 'is violated' "$work/out" || echo "no violated line")
    verdict="FAIL expected $rinv to be violated, got: $got"
  else
    verdict=ok
  fi
  printf '%-4s %4ss %-9s %-4s %s\n' "${verdict%% *}" "$secs" "$expected" "$rtier" "$path"
  if [[ "$verdict" == ok ]]; then
    ok=$((ok + 1))
  else
    bad=$((bad + 1))
    echo "     ${verdict#FAIL }" >&2
    tail -n 5 "$work/out" | sed 's/^/     | /' >&2
  fi
done

status=PASS
((bad == 0)) || status=FAIL
printf '%s: %s run, %s ok, %s failed, %ss wall (tier %s%s%s)\n' "$status" "$ran" "$ok" "$bad" "$((SECONDS - t0))" "$tier" \
  "${only:+, $only}" "${max_seconds:+, $skipped skipped over ${max_seconds}s}"
((bad == 0))
