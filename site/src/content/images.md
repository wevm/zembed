# Custom images

A custom image runs trusted setup code once at build time, so every cell starts with shared helpers already defined. A harness uses one to preload libraries or domain objects without paying their setup cost per cell.

Pass one `-Dimage-script=PATH` per setup script to `zig build`, in execution order. Bundle imports into each script first, and define shared names on `globalThis`. Each cell starts from the recorded realm and mutates its own copy.

**Keep setup synchronous and deterministic.** The builder rejects scripts that leave queued jobs, read the clock or call `Math.random`. Setup shares 2 billion fuel units and a 64 MiB heap, and each script may hold up to 16 MiB.

**Change the contract ID when tool semantics change.** `-Dimage-contract=ID` names the host operations that snapshots expect. A cell built with another contract refuses those snapshots, so an old checkpoint never resumes against changed tools.

Each host loads the image its own way. TypeScript passes the compiled module as the `image` option of `javascript()`, in place of `module`. Zig links the image into the `sdk` module of the same build. Rust reads `ZEMBED_IMAGE_SCRIPTS`, a list of absolute paths, and `ZEMBED_IMAGE_CONTRACT` when its build script runs.

**Example: build a ledger image.** The setup script [`examples/image.js`](https://github.com/wevm/zembed/blob/main/examples/image.js) defines a `ledger` that starts at five. Build it once per host from the zembed source root.

```sh
# TypeScript: the Wasm cell for the image option.
zig build wasm -Dimage-script=examples/image.js -Dimage-contract=ledger-1 -p zig-out/ledger
# Zig: the sdk module and zembed-cell of this build.
zig build -Dimage-script=examples/image.js -Dimage-contract=ledger-1
# Rust: the crate's build script passes these to zig build.
ZEMBED_IMAGE_SCRIPTS="$PWD/examples/image.js" ZEMBED_IMAGE_CONTRACT=ledger-1 cargo build
```

Each program then runs a script that calls the image's `ledger`.

```ts
// Load the custom cell and call the image's ledger.
import { readFile } from 'node:fs/promises'
import { Sandbox } from 'zembed'
import { javascript } from 'zembed/tools'

const bytes = await readFile('zig-out/ledger/bin/zembed-cell.wasm')
const image = await WebAssembly.compile(bytes)
await using sandbox = await Sandbox.create({
  tools: [javascript({ image })],
})

const result = await sandbox.js.exec('text(ledger.add(7))') // [!code highlight]
console.log(result.output)
```

```zig
// The sdk module of this build links the ledger image.
var result = try sandbox.js.exec("text(ledger.add(7))", .{}); // [!code highlight]
defer result.deinit();

std.debug.print("{s}\n", .{result.output[0].text});
```

```rust
// The crate built with ZEMBED_IMAGE_SCRIPTS links the ledger image.
let result = sandbox.js.exec("text(ledger.add(7))").await?; // [!code highlight]

assert_eq!(result.output, [zembed::Output::Text("12".into())]);
```

The cell adds seven to the starting balance of five and emits `12`. A second cell starts at five again. [`examples/image.zig`](https://github.com/wevm/zembed/blob/main/examples/image.zig) moves a snapshot of the image between processes.

> **Deferred scripts**
>
> A script that starts with the line `// Deferred initializer.` stays compressed outside the heap. A later setup script captures `globalThis.__zembedScript` and calls it with the deferred script's index to run it in a cell.
