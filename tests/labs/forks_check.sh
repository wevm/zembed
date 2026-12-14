#!/bin/sh
# Compile the real apply gate or its mutant and compare it with the same TLC graph.
set -eu
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
"$1" build-exe --dep forks --dep graph -Mroot=tests/labs/forks_lab.zig \
  -Mforks="${ZEMBED_MUTANT:-src/files/fork_plan.zig}" -Mgraph=tools/graph.zig \
  -femit-bin="$out/lab" || exit 3
"$out/lab" "$2"
