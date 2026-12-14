#!/bin/sh
# Build outside the timed samples. Use each checkout's own SDK, VM and kernel.
set -eu
out=zig-out/os
mkdir -p "$out"
zig=${ZIG:-zig}
opt=${WASM_OPT:-wasm-opt}
"$zig" build wasm-fs shell-probe -Doptimize=ReleaseSafe -Dwasm-opt="$opt" -j3
if [ ! -x bindings/ts/node_modules/.bin/tsc ]; then
  pnpm --dir bindings/ts install --frozen-lockfile
fi
pnpm --dir bindings/ts exec tsc --noEmit false --outDir dist --rootDir src --ignoreConfig \
  --target esnext --module nodenext --skipLibCheck --strict --exactOptionalPropertyTypes \
  --types node src/lite/index.ts src/programs/index.ts
# Tidy reads every file under bench, including a nested build's default cache.
"$zig" build --build-file bench/forks/build.zig --cache-dir "$PWD/$out/fork-cache" \
  -p "$PWD/$out/forks" -j2
"$zig" build-exe bench/forks/run.zig -OReleaseSafe -femit-bin="$out/run-forks"
"$zig" build-exe -OReleaseSafe --dep kernel -Mroot=bench/jobs/main.zig \
  -Mkernel=src/kernel/root.zig -femit-bin="$out/jobs"
"$zig" build-exe bench/pylib/measure.zig -OReleaseSafe -fstrip -fsingle-threaded \
  -femit-bin="$out/measure"
"$zig" build-exe -OReleaseSafe -fstrip --dep python_vm -Mroot=bench/pylib/candidate.zig \
  -OReleaseSafe -Mpython_vm=src/python/root.zig -femit-bin="$out/candidate"
"$zig" build-exe -target wasm32-freestanding -OReleaseSmall -rdynamic -fno-entry \
  --dep python_vm -Mroot=bench/pylib/candidate.zig -target wasm32-freestanding -OReleaseSmall \
  -Mpython_vm=src/python/root.zig -femit-bin="$out/candidate.wasm"
"$opt" --all-features -Oz --strip-debug --strip-producers "$out/candidate.wasm" \
  -o "$out/candidate.min.wasm"
