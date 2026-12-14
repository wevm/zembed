#!/bin/sh
# Run from the root after the SQLite parity checks in specs/core/010-network.
set -eu
zig build sdk-store --verbose -j2 >zig-out/native-store.log 2>&1
modules=$(sed -n 's|^.* -Mroot=tests/sdk/store.zig \(.*\) -lc --cache-dir .*|\1|p' \
  zig-out/native-store.log)
zig build-exe -j2 -lc -lsqlite3 --dep sdk -Mroot=tests/network/native.zig $modules \
  -femit-bin=zig-out/bin/native-zig

# Cargo places dependencies in deps or in a separate out directory for each crate.
cargo build -j2 --locked --offline --features sqlite --lib
deps=$(find target/debug -type d \( -name out -o -name deps \) | sed 's|^|-Ldependency=|')
rustc --edition 2024 tests/network/native.rs --extern zembed=target/debug/libzembed.rlib \
  $deps -o zig-out/bin/native-rust
node --import ./bindings/ts/scripts/resolve.ts tests/network/native.mjs
