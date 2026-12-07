#!/usr/bin/env bash
# Run TLC on one config and print the result; a counterexample comes out one line per step.
# Usage: check.sh [CONFIG.cfg]   (default MkdirLock.cfg; a bare name is looked up next to this
#   script, a path is taken as given, so ../device-lock/DeviceLock.cfg works too). The spec is the
#   .tla next to the config, named by the config's name up to its first _.
# Needs java 11+ and tla2tools.jar v1.8.0 or later (for ALIAS): $TLA2TOOLS (absolute or relative to
# the current dir), else <repo>/.tools/tla-1.8.0/tla2tools.jar.
# TLC_WORKERS: TLC worker threads (default auto). With more than one, two runs may print different
# counterexamples of the same length; TLC_WORKERS=1 prints the same one every time.
# Exit: 0 no violation | 1 a property is violated | 2 TLC failed to run.
set -euo pipefail
case "$0" in /*/*) here=${0%/*} ;; */*) here=$PWD/${0%/*} ;; *) here=$PWD ;; esac
cfg=${1:-MkdirLock.cfg}
case "$cfg" in /*) ;; */*) cfg=$PWD/$cfg ;; *) cfg=$here/$cfg ;; esac
[[ -r "$cfg" ]] || { echo "check.sh: no config at $cfg" >&2; exit 2; }
# The spec is the config's name up to the first _ (MkdirLock_round2.cfg -> MkdirLock.tla).
spec=${cfg##*/}; spec=${spec%%_*}; spec=${spec%.cfg}.tla
jar=${TLA2TOOLS:-$here/../../.tools/tla-1.8.0/tla2tools.jar}
[[ "$jar" == /* ]] || jar=$PWD/$jar
[[ -r "$jar" ]] || { echo "check.sh: no tla2tools.jar at $jar (set TLA2TOOLS)" >&2; exit 2; }
meta=$(mktemp -d)
trap 'rm -rf "$meta"' EXIT
rc=0
out=$(cd "${cfg%/*}" && java -XX:+UseParallelGC -cp "$jar" tlc2.TLC -deadlock -workers "${TLC_WORKERS:-auto}" -nowarning -noGenerateSpecTE \
  -metadir "$meta" -config "$cfg" "$spec" 2>&1) || rc=$?
grep -E 'states generated|Finished in|No error has been found' <<<"$out" || true
if grep -q 'is violated' <<<"$out"; then
  grep -m1 'is violated' <<<"$out"
  # One line per state: step number, action, then pc, lock, mutex, alive.
  awk '/^State [0-9]+:/ { if (line != "") print line; sub(/ line [0-9]+, col.*>$/, ">"); line = $0; next }
       /^\/\\ / && line != "" { sub(/^\/\\ /, ""); line = line "  " $0 }
       END { if (line != "") print line }' <<<"$out"
  exit 1
fi
((rc == 0)) || { tail -n 20 <<<"$out" >&2; exit 2; }
