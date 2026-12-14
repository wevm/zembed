#!/bin/sh
# Build the pipe copy against the same lab and graphs as the unpatched control.
set -eu
zig=$1
shift
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
"$zig" build-exe -O ReleaseSafe --dep jobpipes --dep graph -Mroot=tests/labs/jobpipes_lab.zig \
  -Mjobpipes="${ZEMBED_MUTANT:-src/kernel/pipe.zig}" -Mgraph=tools/graph.zig \
  -femit-bin="$out/lab" || exit 3
for graph in "$@"; do
  "$out/lab" "$graph"
done
