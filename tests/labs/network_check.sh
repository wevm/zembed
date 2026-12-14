#!/bin/sh
# A compile failure does not count as a lab mismatch.
set -eu
file=${ZEMBED_MUTANT:-src/net/journal.zig}
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
"$1" build-exe -O ReleaseSafe --dep network --dep graph -Mroot=tests/labs/network_lab.zig \
  -Mnetwork="$file" -Mgraph=tools/graph.zig -femit-bin="$out/lab" || exit 3
"$out/lab" "$2"
