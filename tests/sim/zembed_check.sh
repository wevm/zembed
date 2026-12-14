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
"$zig" build-exe -O Debug --cache-dir "$out/cache" --dep js -Mroot=tools/jsimage.zig -Mjs="$out/js/zembed.zig" -femit-bin="$out/jsimage" >/dev/null 2>&1 || exit 3
"$out/jsimage" "$out/realm.img" "$out/realm.stored" src/cell/prelude.js "$out/prelude.lz" >/dev/null 2>&1 || exit 3
printf 'const data align(16 << 10) = @embedFile("realm.stored").*;\npub const bytes: []const u8 = &data;\n' > "$out/image.zig"
"$zig" build-exe -O Debug --cache-dir "$out/cache" --dep js --dep cell -Mroot=tools/dictionary.zig -Mjs="$out/js/zembed.zig" --dep js --dep realm_image --dep cellrun -Mcell="$out/cell/cell.zig" -Mrealm_image="$out/image.zig" -Mcellrun="$cellrun" -femit-bin="$out/dictionary" >/dev/null 2>&1 || exit 3
"$out/dictionary" "$out/dictionary.lz" >/dev/null 2>&1 || exit 3
printf 'pub const dictionary = @embedFile("dictionary.lz");\n' >> "$out/image.zig"
# The image tool builds Debug, which compiles fastest and records the same image. The sim builds
# ReleaseSafe, which keeps every safety check: a clean run of 200 seeds took 85 s this way, 205 s
# with a Debug sim and a ReleaseFast image tool.
"$zig" build-exe -O ReleaseSafe -lc --cache-dir "$out/cache" --dep js --dep cell --dep jsgen -Mroot=tests/sim/zembed.zig -Mjs="$out/js/zembed.zig" --dep js --dep realm_image --dep cellrun -Mcell="$out/cell/cell.zig" -Mrealm_image="$out/image.zig" -Mcellrun="$cellrun" -Mjsgen=tools/jsgen.zig -femit-bin="$out/sim" >/dev/null 2>&1 || exit 3
# The first failing seed ends the run, so a caught mutant costs only the seeds before it.
"$out/sim" "$2" "$3" >/dev/null 2>&1
