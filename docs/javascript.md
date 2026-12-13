# JavaScript setup

## Choose a library

The default image serves `esnext`. `web` adds Web APIs and `node` includes both plus a subset of Node modules. Build with `zig build -Dlib=node`, enable the `node` Cargo feature or select `lib: ['node']` in TypeScript.

The [sandbox](../specs/032-sandbox/) separates custom tools from built-in permissions. Node starts with private files and a synthetic environment. Workspace providers must confine resolved paths to their grants, and custom tools enforce their own policy.

On `wasm32-unknown-unknown`, install Rust’s [`WasmHost`](../bindings/rust/examples/cell.rs) with two clocks and a seed source before a cell starts. Drive timers through `Runtime::start` and `Cell::resolve`. On this target `Runtime::run` returns `Error::Timer` for pending timers.

## Build a custom image

Pass `-Dimage-script` once per trusted JavaScript file, in execution order. The builder runs each script once before it records the [image](../specs/029-realm-images/). Bundle module imports into a classic script first.

```sh
# Install the ledger from examples/image.js and run a cell against it.
zig build -Dimage-script=examples/image.js -Dimage-contract=ledger-1
echo '{"id":"a","source":"text(ledger.add(7))"}' | zig-out/bin/zembed-cell
```

Keep setup synchronous and deterministic. The [builder](../tools/jsimage.zig) allows 10 million fuel units, a 16 MiB heap and 4 MiB per script. It rejects queued jobs, clock reads and calls to `Math.random`.

Use `globalThis` for shared names and call `tools` only from a cell. Supply time, entropy and session data at run time.

## Supply modules and hashing

To serve bundled modules, assign an async function to `globalThis.__zembedImport` during setup. A cell’s `import(specifier, options)` calls it with those arguments. Return a promise for the module namespace.

A setup script can also capture `globalThis.__zembedSha256`. It hashes the bytes of a `Uint8Array` view and returns a fresh 32-byte `Uint8Array`. The builder removes both globals before cells run.

## Load the image

For TypeScript, run `zig build wasm` with the same image flags. Pass the compiled module to `Runtime.create({ image })`.

For Rust, set `ZEMBED_IMAGE_SCRIPTS` to absolute paths with the platform path separator between them. Set `ZEMBED_IMAGE_CONTRACT` to the host contract ID.

If a Rust library owns the image, enable `external-image` on `zembed` to skip the default link step. Its `build.rs` must run `zig build rust` in `DEP_ZEMBED_ROOT` with the image flags and link the resulting static library. Only one crate can supply the image per binary.

## Restore a cell

Change the contract ID when tool semantics change. Restore requires matching script bytes, order, contract and base heap. Keep the matching build for outstanding snapshots.

`zig build test-image` runs the [ledger](../examples/image.js) across native and Wasm [processes](../examples/image.zig). The [TypeScript example](../bindings/ts/examples/basic.ts) restores a cell and answers its original call.
