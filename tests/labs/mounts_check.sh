#!/bin/sh
# The check a planted bug in src/files/live.zig must fail: the lab. The integration check each
# bug must also fail is its `check` in specs/core/008-mounts/tla/mutations.json.
# tools/mutate.zig sets ZEMBED_MUTANT to the patched copy. Without it the real file is checked.
# Thin wrapper (AGENTS.md): no logic of its own. Args: <zig>, then <graph.dot> for each lab config
# in build.zig.
set -eu
zig=$1
shift
file=${ZEMBED_MUTANT:-src/files/live.zig}
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
"$zig" build-exe -O ReleaseSafe --dep mounts --dep graph -Mroot=tests/labs/mounts_lab.zig \
  -Mmounts="$file" -Mgraph=tools/graph.zig -femit-bin="$out/lab" >/dev/null 2>&1 || exit 3
for graph in "$@"; do
  "$out/lab" "$graph" >/dev/null 2>&1
done
