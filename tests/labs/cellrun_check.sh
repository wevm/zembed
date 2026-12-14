#!/bin/sh
# The check a planted bug in src/cell/cellrun.zig must fail: the lab. The integration check each
# bug must also fail is its `check` in specs/javascript/018-cells/tla/mutations.json.
# tools/mutate.zig sets ZEMBED_MUTANT to the patched copy. Without it the real file is checked.
# Thin wrapper (AGENTS.md): no logic of its own. Args: <zig>, then <graph.dot> <Budget> <Slice>
# for each lab config in build.zig.
set -eu
zig=$1
shift
file=${ZEMBED_MUTANT:-src/cell/cellrun.zig}
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
"$zig" build-exe -O ReleaseSafe --dep cellrun --dep graph -Mroot=tests/labs/cellrun_lab.zig -Mcellrun="$file" -Mgraph=tools/graph.zig -femit-bin="$out/lab" >/dev/null 2>&1
while [ $# -ge 3 ]; do
  "$out/lab" "$1" "$2" "$3" >/dev/null 2>&1
  shift 3
done
