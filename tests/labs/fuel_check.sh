#!/bin/sh
# The check a planted bug in src/cell/cellrun.zig's fuel must fail: the fuel lab against the Lean
# model. tools/mutate.zig sets ZEMBED_MUTANT to the patched copy. Without it the real file is
# checked.
# Thin wrapper (AGENTS.md): no logic of its own. Args: <zig> <lean>.
set -eu
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
"$1" build-exe -O ReleaseSafe --cache-dir "$out/cache" --dep cellrun -Mroot=tests/labs/fuel_lab.zig -Mcellrun="${ZEMBED_MUTANT:-src/cell/cellrun.zig}" -femit-bin="$out/lab" >/dev/null 2>&1 || exit 3
"$out/lab" "$2" specs/javascript/018-cells/lean/Fuel.lean >/dev/null 2>&1
