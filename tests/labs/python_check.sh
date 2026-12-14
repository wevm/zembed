#!/bin/sh
# Apply the same graph to the clean module and to each planted bug.
set -eu
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
"$1" build-exe --dep python --dep graph -Mroot=tests/labs/python_lab.zig \
  -Mpython="${ZEMBED_MUTANT:-src/python/delivery.zig}" -Mgraph=tools/graph.zig \
  -femit-bin="$out/lab" || exit 3
"$out/lab" "$2" "$3"
