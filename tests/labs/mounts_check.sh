#!/bin/sh
# Run the real journal decision or the copy that tools/mutate.zig supplies.
set -eu
file=${ZEMBED_MUTANT:-src/mount/recovery.zig}
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
"$1" build-exe -O ReleaseSafe --dep mounts --dep graph -Mroot=tests/labs/mounts_lab.zig \
  -Mmounts="$file" -Mgraph=tools/graph.zig -femit-bin="$out/lab" || exit 3
"$out/lab" "$2"
