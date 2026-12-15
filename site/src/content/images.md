# Custom images

An image captures common JavaScript setup once for all cells. Pass one `-Dimage-script` per trusted script in execution order. Bundle imports first. Define shared names on `globalThis`. Keep setup synchronous and deterministic. The builder rejects queued jobs, clock reads and calls to `Math.random`.

For TypeScript, build the wasm target with the same image flags and pass the compiled module as `image` instead of `module`. For Rust, set `ZEMBED_IMAGE_SCRIPTS` to absolute paths and `ZEMBED_IMAGE_CONTRACT` to the contract ID.

**Example: build a ledger image.**

```sh
# Run from the zembed source root.
zig build -Dimage-script=examples/settle.js -Dimage-script=examples/image.js \
  -Dimage-contract=ledger-1 -p zig-out/ledger
echo '{"id":"a","source":"text(ledger.add(7))"}' \
  | zig-out/ledger/bin/zembed-cell
```

The [ledger](https://github.com/wevm/zembed/tree/f602298/examples/image.js) starts at five. The cell adds seven and emits `12`.

**Defer optional code.**

Start a script with `// Deferred initializer.` on its own line. The builder checks its syntax and stores compressed source outside the heap. A later setup script can capture `globalThis.__zembedScript` before the builder removes it.

Call the captured function with a zero-based index among deferred scripts. Each call compiles and runs the script in the current cell, with its current globals. Compilation costs four fuel units per source byte. Guard the call for once-per-cell setup.

> **Build limits**
>
> Setup shares 10 million fuel units and a 64 MiB heap. Each script may occupy up to 16 MiB.
