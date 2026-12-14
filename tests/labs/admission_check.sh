#!/bin/sh
# Compile failures must not count as a mutation caught by the lab.
set -eu
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
"$1" build-exe -O ReleaseSafe --dep admission --dep graph -Mroot=tests/labs/admission_lab.zig \
  -Madmission="${ZEMBED_MUTANT:-src/shell/admission.zig}" -Mgraph=tools/graph.zig \
  -femit-bin="$out/lab" || exit 3
"$out/lab" "$2"
