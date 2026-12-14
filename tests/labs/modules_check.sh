#!/bin/sh
# The check a planted bug in src/modules.js must fail: the lab. The integration check each
# bug must also fail is its `check` in specs/javascript/012-modules/tla/mutations.json.
# tools/mutate.zig sets ZEMBED_MUTANT to the patched copy, which replaces modules.js in a copy of
# src. Without it the real file is checked.
# Thin wrapper (AGENTS.md): no logic of its own. Args: <zig>, then <graph.dot> <N> for each
# lab config in build.zig.
set -eu
zig=$1
shift
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
cp -R src "$out/js"
cp "${ZEMBED_MUTANT:-src/modules.js}" "$out/js/modules.js"
"$zig" build-exe -O ReleaseSafe --dep modules --dep graph -Mroot=tests/labs/modules_lab.zig \
  -Mmodules="$out/js/zembed.zig" -Mgraph=tools/graph.zig -femit-bin="$out/lab" >/dev/null 2>&1
while [ $# -ge 2 ]; do
  "$out/lab" "$1" "$2" >/dev/null 2>&1
  shift 2
done
