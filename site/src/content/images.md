# Custom images

A custom image runs trusted setup code once, so every cell starts with shared helpers defined.

```mermaid
flowchart LR
  setup["Setup scripts"] -->|"run once"| image["Image"]
  image --> a["Cell"]
  image --> b["Cell"]
  image --> c["Cell"]
```

`Image.build` runs setup scripts on the bundled realm and returns bytes. A runtime with `javascript({ image })` starts every run, session, manual cell and guest child from that state. Each cell mutates its own copy.

**Keep setup synchronous and deterministic.** The builder rejects scripts that leave queued jobs, read the clock or call `Math.random`.

**Example: preload a currency formatter.** The setup script defines `money` once.

```ts
// Setup runs once. Each cell starts from its result.
import { Image, Runtime } from 'zembed'
import { javascript } from 'zembed/tools'

// [!code highlight:6]
const image = await Image.build({
  scripts: [
    `globalThis.money = (cents) =>
  '$' + (cents / 100).toFixed(2)`,
  ],
})

await using runtime = await Runtime.create({
  tools: [javascript({ image })], // [!code highlight]
})
const result = await runtime.js.exec('text(money(4200))')
console.log(result.output) // [{ text: '$42.00', type: 'text' }]
```

```zig
// Setup runs once. Each cell starts from its result.
// [!code highlight:6]
const image = try sdk.images.build(init.gpa, .{
    .scripts = &.{
        \\globalThis.money = (cents) =>
        \\  '$' + (cents / 100).toFixed(2)
    },
});
defer init.gpa.free(image);

var runtime = try sdk.Runtime.create(init.gpa, init.io, .{
    .tools = &.{sdk.javascript(.{ .image = image })}, // [!code highlight]
});
defer runtime.deinit();
var result = try runtime.js.exec("text(money(4200))", .{});
defer result.deinit();

std.debug.print("{s}\n", .{result.output[0].text}); // $42.00
```

```rust
// Setup runs once. Each cell starts from its result.
use zembed::image;
// [!code highlight:8]
let bytes = image::build(&image::BuildOptions {
    scripts: vec![
        "globalThis.money = (cents) =>
    '$' + (cents / 100).toFixed(2)"
            .into(),
    ],
    ..Default::default()
})?;

let runtime = Runtime::with_tool(runtime::JavaScriptOptions {
    image: Some(bytes.into()), // [!code highlight]
    ..Default::default()
})?;
let result = runtime.js.exec("text(money(4200))").await?;

assert_eq!(result.output, [zembed::Output::Text("$42.00".into())]);
```

```swift
// Setup runs once. Each cell starts from its result.
// [!code highlight:3]
let bytes = try Images.build([
  "globalThis.money = (cents) => '$' + (cents / 100).toFixed(2)"
])

// [!code highlight:2]
let runtime = try await Runtime.create(
  Create(tools: [javascript(JavaScriptOptions(image: bytes))]))
let result = try await runtime.js.exec("text(money(4200))")

precondition(result.output == [.text("$42.00")])
```

The cell emits `$42.00` from a formatter it never defined.

**Images check their realm.** An image records its library and a hash of the realm it grew from. Creation rejects an image from another engine build or library. The bytes run on every host.

**Build-time images link setup into the cell.** `tools/host.sh` in a checkout takes the paths of the scripts from `ZEMBED_SCRIPTS`, in order, separated by spaces. `ZEMBED_CONTRACT` names the host operations, and a cell refuses snapshots of another contract.

**Example: build a ledger image.** The setup script [`image.js`](https://github.com/wevm/zembed/blob/main/tests/migration/image.js) defines a `ledger` that starts at five. Build it once per host.

```sh
# Every command below reads these. Each prints the path it built.
export ZEMBED_SCRIPTS="$PWD/tests/migration/image.js" ZEMBED_CONTRACT=ledger-1
# TypeScript: the core module for the module option.
cp "$(tools/host.sh core core esnext)" ledger.wasm
# Zig: the library for -Dlibrary.
tools/host.sh lib host esnext
# Rust: the crate's build script runs tools/host.sh.
ZEMBED_IMAGE_SCRIPTS="$ZEMBED_SCRIPTS" ZEMBED_IMAGE_CONTRACT=ledger-1 cargo build
# Swift: the xcframework that bindings/swift links.
tools/host.sh swift
```

Each program then calls the image's `ledger`.

```ts
// Load the custom core and call the image's ledger.
import { readFile } from 'node:fs/promises'
import { Runtime } from 'zembed'
import { javascript } from 'zembed/tools'

const module = await WebAssembly.compile(
  await readFile('ledger.wasm'),
)
await using runtime = await Runtime.create({
  tools: [javascript({ module })],
})

const result = await runtime.js.exec('text(ledger.add(7))') // [!code highlight]
console.log(result.output) // [{ text: '12', type: 'text' }]
```

```zig
// -Dlibrary names the library with the ledger image.
var result = try runtime.js.exec("text(ledger.add(7))", .{}); // [!code highlight]
defer result.deinit();

std.debug.print("{s}\n", .{result.output[0].text}); // 12
```

```rust
// The crate built with ZEMBED_IMAGE_SCRIPTS links the ledger image.
let result = runtime.js.exec("text(ledger.add(7))").await?; // [!code highlight]

assert_eq!(result.output, [zembed::Output::Text("12".into())]);
```

```swift
// An xcframework built with -Dimage-script links the ledger image.
let result = try await runtime.js.exec("text(ledger.add(7))") // [!code highlight]

precondition(result.output == [.text("12")])
```

The cell adds seven to five and emits `12`. A second cell starts at five again.

> **Deferred scripts**
>
> A build-time script that starts with `// Deferred initializer.` stays compressed outside the heap. A later setup script calls `globalThis.__zembedScript` with its index to run it.
