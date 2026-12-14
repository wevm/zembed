#!/bin/sh
# Compile the mutant with the private volume's sibling modules. Exit 3 for a build failure.
set -eu
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
cp -R src/files "$out/files"
cp "${ZEMBED_MUTANT:-src/files/volume.zig}" "$out/files/volume.zig"
"$1" build-exe -O ReleaseSafe --dep files --dep graph -Mroot=tests/labs/files_lab.zig \
  -Mfiles="$out/files/volume.zig" -Mgraph=tools/graph.zig -femit-bin="$out/lab" || exit 3
"$out/lab" "$2"
