#!/bin/sh
set -eu
mkdir -p .zig-cache
build() {
    "${ZIG:-zig}" build-exe -OReleaseSafe -fstrip --dep mount -Mroot=native.zig \
        -Mmount="$2" -femit-bin=".zig-cache/$1"
    "${ZIG:-zig}" build-exe -target wasm32-freestanding -OReleaseSmall -fstrip -fno-entry \
        --export=prepare --export=run --dep mount -Mroot=worker.zig -Mmount="$2" \
        -femit-bin=.zig-cache/raw.wasm
    "${WASM_OPT:-wasm-opt}" -Oz --converge --all-features --strip-debug --strip-producers \
        .zig-cache/raw.wasm \
        -o ".zig-cache/$1.wasm"
}
build direct direct.zig
build guard ../../src/mount/root.zig
"${ZIG:-zig}" build-exe -OReleaseSafe -fstrip sample.zig -femit-bin=.zig-cache/sample
