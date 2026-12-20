#!/bin/sh
# The check a planted bug in src/shell or src/files must fail: a shell sim over a fixed seed
# range, tests/sim/shell.zig or the root the fourth argument names, built in the mode the
# fifth names (Debug by default). tools/mutate.zig sets
# ZEMBED_MUTANT to the patched copy, named after the file it patches. Without it the real files
# are checked.
# Thin wrapper (AGENTS.md): no logic of its own. Args: <zig> <first seed> <count> [root] [mode].
set -eu
zig=$1
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
# Each file imports its neighbors, so a copy sits in a copy of its directory.
cp -r src/shell "$out/shell"
cp -r src/files "$out/files"
case "${ZEMBED_MUTANT:-}" in
*-volume.zig) cp "$ZEMBED_MUTANT" "$out/files/volume.zig" ;;
?*) cp "$ZEMBED_MUTANT" "$out/shell/$(basename "$ZEMBED_MUTANT" | sed 's/^.*-//')" ;;
esac
# Debug and ReleaseSafe keep every safety check. Debug skips LLVM, so its build stays short for
# bugs caught in a few seeds. ReleaseSafe runs 200 shell seeds on two cores in 157 s with its
# build, against 375 s in Debug. A mutant that does not build exits 3, which mutate counts as
# missed, not caught.
"$zig" build-exe -O "${5:-Debug}" --cache-dir "$out/cache" --dep shell --dep files -Mroot="${4:-tests/sim/shell.zig}" --dep files --dep utils -Mshell="$out/shell/root.zig" -Mfiles="$out/files/volume.zig" -Mutils="$out/shell/utils/root.zig" -femit-bin="$out/sim" >/dev/null 2>&1 || exit 3
# The first failing seed ends the run, so a caught mutant costs only the seeds before it.
"$out/sim" "$2" "$3" >/dev/null 2>&1
