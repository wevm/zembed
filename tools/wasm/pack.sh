#!/bin/sh
# tools/wasm/pack.sh RAW OUT - optimize and compress RAW, the module that tools/wasm/build.sh linked,
# which runs this script at its end.
#
# ZEMBED_PY_EXT is the one of the build, and ZEMBED_WASM_PACK names the program of src/apps/wasm_pack.
# Without it, the script builds that program. It needs wasm-opt 133 and zig.
set -eu
[ $# -eq 2 ] || { echo "usage: tools/wasm/pack.sh RAW OUT" >&2; exit 1; }
tools=$(CDPATH='' cd "$(dirname "$0")" && pwd)
root=$tools
until [ -z "$root" ] || [ -f "$root/include/zembed.h" ]; do root=${root%/*}; done
raw=$1
out=$2
work=$(mktemp -d "${TMPDIR:-/tmp}/zembed-pack.XXXXXX")
trap 'rm -rf "$work"' EXIT
pack=${ZEMBED_WASM_PACK:-}
if [ -z "$pack" ]; then
  pack=$work/wasm_pack
  (cd "$root" && blood build src/apps/wasm_pack --release -o "$pack") >&2
fi

# The flags include the SIMD that Blood's std uses. The 16 MiB stack comes first, so no
# object lies in the lowest 1,024 bytes. Flat code lays out its blocks again, which saves 5,700 bytes
# of the cell. Binaryen cannot flatten the exception handlers of the C extensions. A function with one
# caller stays apart above 2,000 bytes, since an engine compiles a function whole when it first runs.
if [ -z "${ZEMBED_PY_EXT:-}" ]; then set -- --flatten --rereloop; else set -- --enable-exception-handling; fi
"${WASM_OPT:-wasm-opt}" "$@" -Oz -Oz --converge --strip-debug --strip-producers --enable-bulk-memory-opt \
  --enable-call-indirect-overlong --enable-extended-const --enable-multivalue --enable-mutable-globals \
  --enable-nontrapping-float-to-int --enable-sign-ext --enable-simd --reorder-functions --one-caller-inline-max-function-size=2000 \
  --low-memory-unused "$raw" -o "$work/small.wasm"

# wasm_pack compresses the data segments and makes `zcc_unpack` the start function.
"$pack" 16777216 "$work/small.wasm" "$work/packed.wasm"

# pool.zig keeps repeated constants in globals, which saves 22 KB of the cell and 49 KB of the core. It
# does not read exception handlers.
[ -z "${ZEMBED_PY_EXT:-}" ] || { mv "$work/packed.wasm" "$out"; exit; }
zig run -OReleaseSafe --cache-dir "$work/zig" "$tools/pool.zig" -- --self-test
zig run -OReleaseSafe --cache-dir "$work/zig" "$tools/pool.zig" -- "$work/packed.wasm" "$out"
