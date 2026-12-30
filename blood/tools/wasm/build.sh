#!/bin/sh
# blood/tools/wasm/build.sh cell|core|core-sh|core-py OUT - build a module for JavaScript hosts from
# Blood, a drop-in for the Zig one: `zembed-cell.wasm`, `zembed-core.wasm` without the shell and
# Python, `zembed-core-sh.wasm` with the shell, or `zembed-core-py.wasm` with both (`cellWasm` and
# `coreWasm` in build.zig).
#
# Run it from anywhere after `zig build realm` and blood/tools/realm/realm.zig, with BLOOD_CC, zig and
# wasm-opt 133 on the machine, and LLVM's tools in ZEMBED_LLVM_BIN (/usr/lib/llvm-22/bin). It takes
# about two minutes. ZEMBED_RAW names a file that receives the linked module with its symbol names,
# before wasm-opt and the packer, and ZEMBED_LINK_DIR a directory that keeps what link.zig writes.
#
# The program comes from a copy of the tree whose js/features.blood turns off what the Zig module
# leaves out. The copy only hints at each inline that the native build forces, since they cost the
# cell 350 KB at `--opt z`. link.zig forces the few that a hot loop needs.
set -eu
usage() { echo "usage: blood/tools/wasm/build.sh cell|core|core-sh|core-py OUT" >&2; exit 1; }
[ $# -eq 2 ] || usage
tools=$(CDPATH='' cd "$(dirname "$0")" && pwd)
root=$(CDPATH='' cd "$tools/../../.." && pwd)
case $2 in /*) out=$2 ;; *) out=$PWD/$2 ;; esac
case $1 in
cell) entry=apps/zembed_cell_wasm off='[A-Z_]*' ;;
core | core-sh | core-py) entry=capi off='SPEED\|STORED_IMAGE\|REUSE_MODULES' ;;
*) usage ;;
esac

# The path stays the same between runs, so Blood's cache holds.
tree=${ZEMBED_WASM_TREE:-${TMPDIR:-/tmp}/zembed-wasm-tree}
rm -rf "$tree"
cp -R "$root/blood" "$tree"
sed "s/^pub const \($off\): bool = true$/pub const \1: bool = false/" "$root/blood/js/features.blood" >"$tree/js/features.blood"
for file in files/features sdk/sha1; do
  sed "s/^const SPEED: bool = true\$/const SPEED: bool = false/" "$root/blood/$file.blood" >"$tree/$file.blood"
done
if [ "$1" = core ] || [ "$1" = core-sh ]; then
  # Python leaves its `deflate`, which the shell inflates with.
  rm -rf "$tree/apps/py_probe"
  find "$tree/python" -mindepth 1 -maxdepth 1 ! -name package.blood ! -name deflate -exec rm -rf {} +
  mv "$tree/tools/wasm/no_python.blood" "$tree/python/python.blood"
  mv "$tree/tools/wasm/no_python_host.blood" "$tree/python/host.blood"
  sed 's#"apps/py_probe", ##' "$root/blood/workspace.blood" >"$tree/workspace.blood"
fi
if [ "$1" = core ]; then
  # Nothing but the package's file stays of the shell, so its test program goes too.
  rm -rf "$tree/apps/shell_probe" "$tree/shell"
  mkdir "$tree/shell"
  cp "$root/blood/shell/package.blood" "$tree/shell/package.blood"
  mv "$tree/tools/wasm/no_shell.blood" "$tree/shell/shell.blood"
  sed 's#"apps/shell_probe", ##; s#"apps/py_probe", ##' "$root/blood/workspace.blood" >"$tree/workspace.blood"
fi
grep -rl --include='*.blood' '^ *@inline(always)$' "$tree" | while read -r file; do
  sed 's/^\( *\)@inline(always)$/\1@inline/' "$file" >"$file.hint"
  mv "$file.hint" "$file"
done
work=$(mktemp -d "${TMPDIR:-/tmp}/zembed-wasm.XXXXXX")
trap 'rm -rf "$work" "$tree"' EXIT

# Every function the module exports.
if [ "$1" = cell ]; then
  # The shim is a native object, so it keeps the exports it declares.
  sed -n 's/^@export("\([a-z_]*\)").*/\1/p' "$root/blood/apps/zembed_cell_wasm/exports.blood" >"$work/exports"
else
  grep -ohE '\bzembed_[a-z_]+\(' "$root/include/zembed.h" | tr -d '(' | sort -u >"$work/exports"
  sed -n '/#define/!s/.*EXPORT(\([a-z_]*\)).*/\1/p' "$root/blood/capi/js.inc.h" >>"$work/exports"
  "${BLOOD_CC:-clang}" --target=wasm32-unknown-unknown -std=c23 -Oz -flto=full -mbulk-memory -c "$root/blood/capi/abi.c" -o "$work/abi.bc"
  export ZEMBED_LINK_EXTRA="$work/abi.bc"
fi

# link.zig links the module, and optimizes the whole program a second time.
export BLOOD_WASM_LD="$tree/wasm-ld" ZEMBED_LINK_DIR="${ZEMBED_LINK_DIR:-$work}" ZEMBED_LINK_EXPORTS="$work/exports"
zig build-exe -OReleaseSafe --cache-dir "$work/zig" "$tools/link.zig" -femit-bin="$BLOOD_WASM_LD"
"$BLOOD_WASM_LD" --self-test
(cd "$tree" && blood build "$entry" --release --emit cdylib --target wasm32-unknown-unknown \
  --opt z --strip-blame --lto full -o "$work/raw.wasm")
[ -z "${ZEMBED_RAW:-}" ] || cp "$work/raw.wasm" "$ZEMBED_RAW"

# The flags of build.zig, with the SIMD that Blood's std uses. The 16 MiB stack comes first, so no
# object lies in the lowest 1,024 bytes. Flat code lays out its blocks again, which saves 5,700 bytes
# of the cell.
"${WASM_OPT:-wasm-opt}" --flatten --rereloop -Oz -Oz --converge --strip-debug --strip-producers --enable-bulk-memory-opt \
  --enable-call-indirect-overlong --enable-extended-const --enable-multivalue --enable-mutable-globals \
  --enable-nontrapping-float-to-int --enable-sign-ext --enable-simd --reorder-functions \
  --low-memory-unused "$work/raw.wasm" -o "$work/small.wasm"

# tools/pack.zig compresses the data segments and makes `zcc_unpack` the start function.
(cd "$root" && zig run -OReleaseSafe --dep js -Mroot=tools/pack.zig -Mjs=src/zembed.zig -- \
  16777216 "$work/small.wasm" "$work/packed.wasm")

# pool.zig keeps repeated constants in globals, which saves 22 KB of the cell and 49 KB of the core.
zig run -OReleaseSafe --cache-dir "$work/zig" "$tools/pool.zig" -- --self-test
zig run -OReleaseSafe --cache-dir "$work/zig" "$tools/pool.zig" -- "$work/packed.wasm" "$out"
