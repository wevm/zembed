#!/bin/sh
# tools/wasm/build.sh KIND OUT - build a WebAssembly module or library. KIND is one of these:
#
#   cell       cell-ts     `zembed-cell.wasm`, and `zembed-cell-ts.wasm` with the TypeScript parser
#   core       lib         the runtime core without the shell and Python
#   core-sh    lib-sh      with the shell
#   core-py    lib-py      with both
#
# A `core` is a module for JavaScript hosts, and a `lib` a static library for a wasm32 program.
#
# Run it from anywhere after `tools/images.sh realm IMAGE`, which selects the image the output
# holds, and for Python `tools/images.sh python`. An Intl image takes `english`, since a host
# supplies the other locales. The script needs BLOOD_CC, zig and wasm-opt 133 on the machine, and
# LLVM's tools in ZEMBED_LLVM_BIN (/usr/lib/llvm-22/bin). It takes about two minutes. ZEMBED_RAW
# names a file that receives the linked module with its symbol names, before wasm-opt and the
# packer, and ZEMBED_LINK_DIR a directory that keeps what link.zig writes.
#
# ZEMBED_PY_EXT names a directory of C extensions that `core-py` links into Python
# (tools/pyext/apply.sh).
#
# The program comes from a copy of the tree whose js/features.blood turns off what a module
# leaves out. The copy only hints at each inline that the native build forces, since they cost the
# cell 350 KB at `--opt z`. link.zig forces the few that a hot loop needs.
set -eu
usage() { echo "usage: tools/wasm/build.sh KIND OUT" >&2; exit 1; }
[ $# -eq 2 ] || usage
tools=$(CDPATH='' cd "$(dirname "$0")" && pwd)
root=$(CDPATH='' cd "$(dirname "$0")" && pwd)
until [ -z "$root" ] || [ -f "$root/include/zembed.h" ]; do root=${root%/*}; done
case $2 in /*) out=$2 ;; *) out=$PWD/$2 ;; esac
# A release's BLOOD_CPU=generic is for native code. Here it would add 111 KB to the cell.
unset BLOOD_CPU
case $1 in
cell) entry=src/apps/zembed_cell_wasm off='SPEED\|LOOPS\|STORED_IMAGE\|MODULES\|REUSE_MODULES\|TYPESCRIPT' ;;
cell-ts) entry=src/apps/zembed_cell_wasm off='SPEED\|LOOPS\|STORED_IMAGE\|MODULES\|REUSE_MODULES' ;;
core | core-sh | core-py | lib | lib-sh | lib-py) entry=src/capi off='SPEED\|STORED_IMAGE\|REUSE_MODULES' ;;
*) usage ;;
esac
# Setup scripts of a custom image hash with a native that Web Crypto uses too.
if [ $entry != src/capi ] && grep -q '^pub const LIB: u32 = 0$' "$root/src/realm/image.blood"; then
  off="$off\|CUSTOM_IMAGE"
fi

# The path stays the same between runs, so Blood's cache holds.
tree=${ZEMBED_WASM_TREE:-${TMPDIR:-/tmp}/zembed-wasm-tree}
rm -rf "$tree"
"$root/tools/copy.sh" "$tree"
sed "s/^pub const \($off\): bool = true$/pub const \1: bool = false/" "$root/src/js/features.blood" >"$tree/src/js/features.blood"
sed "s/^pub const SPEED: bool = true\$/pub const SPEED: bool = false/" "$root/src/files/features.blood" >"$tree/src/files/features.blood"
case $1 in
core | lib) "$tools/../without/apply.sh" "$tree" none ;;
core-sh | lib-sh) "$tools/../without/apply.sh" "$tree" sh ;;
esac
extensions=
[ "$1" != core-py ] || extensions=${ZEMBED_PY_EXT:-}
if [ -n "$extensions" ]; then
  "$tools/../pyext/apply.sh" "$tree" "$extensions" -Dtarget=wasm32-freestanding -Doptimize=ReleaseSmall
  # The C library of the extensions allocates in the C heap and writes to the guest, unlike Blood's.
  export ZEMBED_LINK_APART="$tree/src/pyext/lib/symbols"
  "${ZEMBED_LLVM_BIN:-/usr/lib/llvm-22/bin}/llvm-nm" --defined-only --extern-only --just-symbol-name "$tree/src/pyext/lib/libpyext.a" 2>/dev/null |
    sed '/:$/d; /^$/d' | sort -u >"$ZEMBED_LINK_APART"
fi
grep -rl --include='*.blood' '^ *@inline(always)$' "$tree" | while read -r file; do
  sed 's/^\( *\)@inline(always)$/\1@inline/' "$file" >"$file.hint"
  mv "$file.hint" "$file"
done
work=$(mktemp -d "${TMPDIR:-/tmp}/zembed-wasm.XXXXXX")
trap 'rm -rf "$work" "$tree"' EXIT

# Every function the module exports.
if [ "$entry" != src/capi ]; then
  # The shim is a native object, so it keeps the exports it declares.
  sed -n 's/^@export("\([a-z_]*\)").*/\1/p' "$root/src/apps/zembed_cell_wasm/exports.blood" >"$work/exports"
  [ "$1" = cell-ts ] || sed -i.all '/^zcc_start_ts$/d' "$work/exports"
  # A host reads the module's library and Intl from the exports that only such an image has.
  grep -q '^pub const LIB: u32 = 0$' "$root/src/realm/image.blood" && sed -i.all '/^zcc_bind$/d; /^zcc_lib$/d' "$work/exports"
  grep -q '^pub const INTL: bool = true$' "$root/src/realm/image.blood" || sed -i.all '/^zcc_intl$/d' "$work/exports"
else
  grep -ohE '\bzembed_[a-z_]+\(' "$root/include/zembed.h" | tr -d '(' | sort -u >"$work/exports"
  # A program that links the library passes function pointers, so it needs no export for JavaScript.
  define=
  case $1 in
  lib*) define=-DZEMBED_LIBRARY; rm -f "$out"; export ZEMBED_LINK_ARCHIVE="$out" ;;
  *) sed -n '/#define/!s/.*EXPORT(\([a-z_]*\)).*/\1/p' "$root/src/capi/js.inc.h" >>"$work/exports" ;;
  esac
  "${BLOOD_CC:-clang}" --target=wasm32-unknown-unknown -std=c23 -Oz -flto=full -mbulk-memory $define -c "$root/src/capi/abi.c" -o "$work/abi.bc"
  export ZEMBED_LINK_EXTRA="$work/abi.bc"
fi

# link.zig links the module, and optimizes the whole program a second time.
export BLOOD_WASM_LD="$tree/wasm-ld" ZEMBED_LINK_DIR="${ZEMBED_LINK_DIR:-$work}" ZEMBED_LINK_EXPORTS="$work/exports"
zig build-exe -OReleaseSafe --cache-dir "$work/zig" "$tools/link.zig" -femit-bin="$BLOOD_WASM_LD"
"$BLOOD_WASM_LD" --self-test
# The program that packs the module builds beside it, which takes the longest.
packer=
if [ -z "${ZEMBED_LINK_ARCHIVE:-}" ]; then
  (cd "$root" && blood build src/apps/wasm_pack --release -o "$work/wasm_pack") >"$work/packer" 2>&1 &
  packer=$!
fi
(cd "$tree" && blood build "$entry" --release --emit cdylib --target wasm32-unknown-unknown \
  --opt z --strip-blame --lto full -o "$work/raw.wasm")
[ -z "${ZEMBED_RAW:-}" ] || cp "$work/raw.wasm" "$ZEMBED_RAW"
if [ -n "${ZEMBED_LINK_ARCHIVE:-}" ]; then
  [ -f "$out" ] || { echo "build: the link wrote no library" >&2; exit 1; }
  exit
fi

# The flags include the SIMD that Blood's std uses. The 16 MiB stack comes first, so no
# object lies in the lowest 1,024 bytes. Flat code lays out its blocks again, which saves 5,700 bytes
# of the cell. Binaryen cannot flatten the exception handlers of the C extensions.
if [ -z "$extensions" ]; then set -- --flatten --rereloop; else set -- --enable-exception-handling; fi
"${WASM_OPT:-wasm-opt}" "$@" -Oz -Oz --converge --strip-debug --strip-producers --enable-bulk-memory-opt \
  --enable-call-indirect-overlong --enable-extended-const --enable-multivalue --enable-mutable-globals \
  --enable-nontrapping-float-to-int --enable-sign-ext --enable-simd --reorder-functions \
  --low-memory-unused "$work/raw.wasm" -o "$work/small.wasm"

# wasm_pack compresses the data segments and makes `zcc_unpack` the start function.
wait "$packer" || { cat "$work/packer" >&2; exit 1; }
"$work/wasm_pack" 16777216 "$work/small.wasm" "$work/packed.wasm"

# pool.zig keeps repeated constants in globals, which saves 22 KB of the cell and 49 KB of the core. It
# does not read exception handlers.
[ -z "$extensions" ] || { mv "$work/packed.wasm" "$out"; exit; }
zig run -OReleaseSafe --cache-dir "$work/zig" "$tools/pool.zig" -- --self-test
zig run -OReleaseSafe --cache-dir "$work/zig" "$tools/pool.zig" -- "$work/packed.wasm" "$out"
