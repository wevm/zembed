#!/bin/sh
# The check a planted bug in src, src/cell/cell.zig, or src/cell/cellrun.zig must fail: the zembed
# sim over a fixed seed range. tools/mutate.zig sets ZEMBED_MUTANT to the patched copy, named
# after the file it patches. Without it the real files are checked.
# Thin wrapper (AGENTS.md): no logic of its own. Args: <zig> <first seed> <count>.
set -eu
zig=$1
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
# Each file imports its neighbors, so a copy sits in a copy of its directory.
cp -r src "$out/js"
cp -r src/cell "$out/cell"
cellrun=src/cell/cellrun.zig
case "${ZEMBED_MUTANT:-}" in
*-cellrun.zig) cellrun=$ZEMBED_MUTANT ;;
*-cell.zig) cp "$ZEMBED_MUTANT" "$out/cell/cell.zig" ;;
?*) cp "$ZEMBED_MUTANT" "$out/js/$(basename "$ZEMBED_MUTANT" | sed 's/^.*-//')" ;;
esac
# The realm image comes from the patched engine, as `zig build` records it (tools/jsimage.zig),
# and the sim embeds the stored one, as native cells do.
# Exit 3, a mutant that does not build, which mutate counts as missed, not caught.
"$zig" build-exe -O Debug --cache-dir "$out/cache" --dep js --dep intl -Mroot=tools/jsimage.zig -Mjs="$out/js/zembed.zig" -Mintl=src/intl/intl.zig -femit-bin="$out/jsimage" >/dev/null 2>&1 || exit 3
"$out/jsimage" "$out/realm.img" "$out/realm.stored" src/cell/prelude.js "$out/prelude.lz" "$out/engine.sum" >/dev/null 2>&1 || exit 3
# The image module declares what build.zig's `imageModules` declares for an esnext image.
printf '%s\n' 'pub const engine = @import("std").mem.readInt(u64, @embedFile("engine.sum")[0..8], .little);' \
  'const data align(16 << 10) = @embedFile("realm.stored").*;' 'pub const bytes: []const u8 = &data;' > "$out/image.zig"
# Both build Debug, which keeps every safety check and skips LLVM: the sim compiled in 1.7 s, where
# ReleaseSafe took 57 s on 4 cores. A mutant stops at its first failing seed, so the build
# dominates. The unpatched run of all seeds uses the build's ReleaseSafe sim instead.
"$zig" build-exe -O Debug -lc --cache-dir "$out/cache" --dep js --dep cell --dep jsgen -Mroot=tests/sim/zembed.zig -Mjs="$out/js/zembed.zig" --dep js --dep realm_image --dep cellrun --dep intl -Mcell="$out/cell/cell.zig" -Mrealm_image="$out/image.zig" -Mcellrun="$cellrun" -Mintl=src/intl/intl.zig -Mjsgen=tools/jsgen.zig -femit-bin="$out/sim" >/dev/null 2>&1 || exit 3
# The first failing seed ends the run, so a caught mutant costs only the seeds before it.
"$out/sim" "$2" "$3" >/dev/null 2>&1
