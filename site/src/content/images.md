# Building a custom image

Prepare common JavaScript once when the same setup would otherwise run in every cell. The example below builds a ledger with an initial total of five. The cell adds seven and emits `12`.

```sh
# Run from the zembed source root.
zig build -Dimage-script=examples/image.js \
  -Dimage-contract=ledger-1 -p zig-out/ledger
echo '{"id":"a","source":"text(ledger.add(7))"}' \
  | zig-out/ledger/bin/zembed-cell
```

Pass one `-Dimage-script` per trusted script in execution order. Bundle imports first. Define shared names on `globalThis`. Keep setup synchronous and deterministic. The builder rejects queued jobs, clock reads and calls to `Math.random`.

For TypeScript, build the wasm target with the same image flags and pass the compiled module as `image` instead of `module`. For Rust, set `ZEMBED_IMAGE_SCRIPTS` to absolute paths and `ZEMBED_IMAGE_CONTRACT` to the contract ID.

> **Build limits**
>
> Setup shares 10 million fuel units and a 16 MiB heap. Each script may occupy up to 4 MiB. [Ledger source](https://github.com/wevm/zembed/tree/db4d4e0e178db77e0958185eec975274787f7b3d/examples/image.js)
