#!/bin/sh
# Compare the selected protocol with the graph. A compiler failure cannot catch a mutant.
set -eu
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
"$1" build-exe --dep recovery --dep graph -Mroot=tests/labs/recovery_lab.zig \
  -Mrecovery="${ZEMBED_MUTANT:-src/recovery/protocol.zig}" -Mgraph=tools/graph.zig \
  -femit-bin="$out/lab" || exit 3
"$out/lab" "$2"
