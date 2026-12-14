#!/bin/sh
# The check a planted bug in src/promise.zig must fail: the lab. The integration check each
# bug must also fail is its `check` in specs/javascript/011-promises/tla/mutations.json.
# tools/mutate.zig sets ZEMBED_MUTANT to the patched copy, which replaces promise.zig in a copy of
# src. Without it the real file is checked.
# Thin wrapper (AGENTS.md): no logic of its own. Args: <zig>, then <graph.dot> <N> <R> for each
# lab config in build.zig.
set -eu
zig=$1
shift
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
cp -R src "$out/js"
cp "${ZEMBED_MUTANT:-src/promise.zig}" "$out/js/promise.zig"
"$zig" build-exe -O ReleaseSafe --dep jobs --dep graph -Mroot=tests/labs/jobs_lab.zig \
  -Mjobs="$out/js/zembed.zig" -Mgraph=tools/graph.zig -femit-bin="$out/lab" >/dev/null 2>&1
while [ $# -ge 3 ]; do
  "$out/lab" "$1" "$2" "$3" >/dev/null 2>&1
  shift 3
done
