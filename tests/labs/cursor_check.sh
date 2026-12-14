#!/bin/sh
# Compile the cursor mutant apart from the integration check in test-utils.
set -eu
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
"$1" build-exe -O ReleaseSafe --dep cursor --dep graph -Mroot=tests/labs/cursor_lab.zig \
  -Mcursor="${ZEMBED_MUTANT:-src/utils/cursor.zig}" -Mgraph=tools/graph.zig \
  -femit-bin="$out/lab" || exit 3
"$out/lab" "$2"
