#!/bin/sh
# blood/tools/wasm/build.sh OUT - build zembed-cell.wasm from Blood, a drop-in for the Zig module.
#
# Run it from anywhere after `zig build realm` and blood/tools/realm/realm.zig, with BLOOD_CC, zig and
# wasm-opt 133 on the machine, and LLVM's tools in ZEMBED_LLVM_BIN (/usr/lib/llvm-22/bin). It takes
# about two minutes. ZEMBED_RAW names a file that receives the linked module with its symbol names,
# before wasm-opt and the packer.
#
# The program comes from a copy of the tree whose js/features.blood has every feature off, as
# `cellWasm` in build.zig sets them for the default module. `--opt z` compiles each function for size
# and ignores `@inline(always)`, which the native build needs and which costs this one 350 KB.
set -eu
[ $# -eq 1 ] || { echo "usage: blood/tools/wasm/build.sh OUT" >&2; exit 1; }
tools=$(CDPATH='' cd "$(dirname "$0")" && pwd)
root=$(CDPATH='' cd "$tools/../../.." && pwd)
case $1 in /*) out=$1 ;; *) out=$PWD/$1 ;; esac

# The path stays the same between runs, so Blood's cache holds.
tree=${ZEMBED_WASM_TREE:-${TMPDIR:-/tmp}/zembed-wasm-tree}
rm -rf "$tree"
cp -R "$root/blood" "$tree"
sed 's/: bool = true$/: bool = false/' "$root/blood/js/features.blood" >"$tree/js/features.blood"
work=$(mktemp -d "${TMPDIR:-/tmp}/zembed-wasm.XXXXXX")
trap 'rm -rf "$work" "$tree"' EXIT

# link.zig links the module, and optimizes the whole program a second time.
export BLOOD_WASM_LD="$tree/wasm-ld" ZEMBED_LINK_DIR="$work"
zig build-exe -OReleaseSafe --cache-dir "$work/zig" "$tools/link.zig" -femit-bin="$BLOOD_WASM_LD"
"$BLOOD_WASM_LD" --self-test
(cd "$tree" && blood build apps/zembed_cell_wasm --release --emit cdylib --target wasm32-unknown-unknown \
  --opt z --strip-blame --lto full -o "$work/raw.wasm")
[ -z "${ZEMBED_RAW:-}" ] || cp "$work/raw.wasm" "$ZEMBED_RAW"

# The flags of `cellWasm`, with the SIMD that Blood's std uses.
"${WASM_OPT:-wasm-opt}" -Oz --converge --strip-debug --strip-producers --enable-bulk-memory-opt \
  --enable-call-indirect-overlong --enable-extended-const --enable-multivalue --enable-mutable-globals \
  --enable-nontrapping-float-to-int --enable-sign-ext --enable-simd --const-hoisting --reorder-functions \
  "$work/raw.wasm" -o "$work/small.wasm"

# tools/pack.zig compresses the data segments and makes `zcc_unpack` the start function.
(cd "$root" && zig run -OReleaseSafe --dep js -Mroot=tools/pack.zig -Mjs=src/zembed.zig -- \
  16777216 "$work/small.wasm" "$work/packed.wasm")
mv "$work/packed.wasm" "$out"
