# Custom images

A custom image runs trusted setup code once, so every cell starts with shared helpers already defined. A harness uses one to preload libraries or domain objects without paying their setup cost per cell.

`Image.build` runs setup scripts on the bundled realm and returns the result as bytes. A sandbox that registers `javascript({ image })` starts every fresh run, session, manual cell and guest child from that state. Each cell mutates its own copy.

**Keep setup synchronous and deterministic.** Scripts run in order as global code and define shared names on `globalThis`. The builder rejects scripts that leave queued jobs, read the clock or call `Math.random`. Setup shares 100 million fuel units and a 64 MiB heap by default.

**Example: preload a currency formatter.** The setup script defines `money` once, and every cell calls it without defining it.

```ts
// Setup runs once. Each cell starts from its result.
import { Image, Sandbox } from 'zembed'
import { javascript } from 'zembed/tools'

// [!code highlight:6]
const image = await Image.build({
  scripts: [
    `globalThis.money = (cents) =>
  '$' + (cents / 100).toFixed(2)`,
  ],
})

await using sandbox = await Sandbox.create({
  tools: [javascript({ image })], // [!code highlight]
})
const result = await sandbox.js.exec('text(money(4200))')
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

var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .tools = &.{sdk.javascript(.{ .image = image })}, // [!code highlight]
});
defer sandbox.deinit();
var result = try sandbox.js.exec("text(money(4200))", .{});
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

let sandbox = Sandbox::with_tool(sandbox::JavaScriptOptions {
    image: Some(bytes.into()), // [!code highlight]
    ..Default::default()
})?;
let result = sandbox.js.exec("text(money(4200))").await?;

assert_eq!(result.output, [zembed::Output::Text("$42.00".into())]);
```

```swift
// Setup runs once. Each cell starts from its result.
// [!code highlight:3]
let bytes = try Images.build([
  "globalThis.money = (cents) => '$' + (cents / 100).toFixed(2)"
])

// [!code highlight:2]
let sandbox = try await Sandbox.create(
  Create(tools: [javascript(JavaScriptOptions(image: bytes))]))
let result = try await sandbox.js.exec("text(money(4200))")

precondition(result.output == [.text("$42.00")])
```

The cell emits `$42.00` from a formatter it never defined.

|Step|TypeScript|Zig|Rust|Swift|
|---|---|---|---|---|
|Build|`Image.build({ scripts, lib, memoryBytes })`|`sdk.images.build(gpa, .{ .scripts, .memory_bytes, .diagnostic })`|`image::build(&BuildOptions { scripts, memory_bytes })`|`Images.build(scripts, memoryBytes:)`|
|Check|`Image.validate(image)`|`sdk.images.validate(image)`|`image::validate(&image)`|`Images.validate(image)`|
|Use|`javascript({ image })`|`sdk.javascript(.{ .image = image })`|`JavaScriptOptions { image: Some(..) }`|`JavaScriptOptions(image:)`|
|Setup failure|`image-setup`|`error.ClockDuringSetup` and the other setup errors|`HostError::ImageSetup(text)`|`HostError.imageSetup(text)`|
|Rejected image|`invalid-image`|`error.InvalidImage`|`HostError::InvalidImage`|`HostError.invalidImage`|

**Images check their realm.** An image records its library and a hash of the bundled realm it grew from. `validate` and sandbox creation reject an image from another engine build or library, and an image whose heap fails its checksum. The bytes stay the same across hosts, so an image built in Rust runs in TypeScript and Zig.

**Nested runs share the image's code and strings.** The memory budget counts them once, so a guest's nested run fits the 64 MiB default on an Intl image. On Linux each cell keeps a private copy of a runtime image's shared bytes, so resident memory exceeds what the budget counts.

**TypeScript picks the module from the image.** An image built with `lib: ['web']` loads the Web module, and a `lib` option that disagrees with the image throws. A native build links one library, so it accepts only images of that library.

**Build-time images link setup into the cell itself.** Pass one `-Dimage-script=PATH` per setup script to `zig build`, in execution order. The same rules apply, with 2 billion fuel units, and each script may hold up to 16 MiB.

**Change the contract ID when tool semantics change.** `-Dimage-contract=ID` names the host operations that snapshots expect. A cell built with another contract refuses those snapshots, so an old checkpoint never resumes against changed tools.

Each host loads a build-time image its own way. TypeScript passes the compiled module as the `module` option of `javascript()`. Zig links the image into the `sdk` module of the same build. Rust reads `ZEMBED_IMAGE_SCRIPTS`, a list of absolute paths, and `ZEMBED_IMAGE_CONTRACT` when its build script runs. Swift links the image into the xcframework of the same `zig build swift`.

**Example: build a ledger image.** The setup script [`examples/image.js`](https://github.com/wevm/zembed/blob/main/examples/image.js) defines a `ledger` that starts at five. Build it once per host from the zembed source root.

```sh
# TypeScript: the core modules for the module option.
zig build core-wasm -Dimage-script=examples/image.js -Dimage-contract=ledger-1 -p zig-out/ledger
# Zig: the sdk module and zembed-cell of this build.
zig build -Dimage-script=examples/image.js -Dimage-contract=ledger-1
# Rust: the crate's build script passes these to zig build.
ZEMBED_IMAGE_SCRIPTS="$PWD/examples/image.js" ZEMBED_IMAGE_CONTRACT=ledger-1 cargo build
# Swift: the xcframework that bindings/swift links.
zig build swift -Dimage-script=examples/image.js -Dimage-contract=ledger-1
```

Each program then runs a script that calls the image's `ledger`.

```ts
// Load the custom core and call the image's ledger.
import { readFile } from 'node:fs/promises'
import { Sandbox } from 'zembed'
import { javascript } from 'zembed/tools'

const module = await WebAssembly.compile(
  await readFile('zig-out/ledger/core-wasm/zembed-core.wasm'),
)
await using sandbox = await Sandbox.create({
  tools: [javascript({ module })],
})

const result = await sandbox.js.exec('text(ledger.add(7))') // [!code highlight]
console.log(result.output) // [{ text: '12', type: 'text' }]
```

```zig
// The sdk module of this build links the ledger image.
var result = try sandbox.js.exec("text(ledger.add(7))", .{}); // [!code highlight]
defer result.deinit();

std.debug.print("{s}\n", .{result.output[0].text}); // 12
```

```rust
// The crate built with ZEMBED_IMAGE_SCRIPTS links the ledger image.
let result = sandbox.js.exec("text(ledger.add(7))").await?; // [!code highlight]

assert_eq!(result.output, [zembed::Output::Text("12".into())]);
```

```swift
// An xcframework built with -Dimage-script links the ledger image.
let result = try await sandbox.js.exec("text(ledger.add(7))") // [!code highlight]

precondition(result.output == [.text("12")])
```

The cell adds seven to the starting balance of five and emits `12`. A second cell starts at five again. [`examples/image.zig`](https://github.com/wevm/zembed/blob/main/examples/image.zig) moves a snapshot of the image between processes.

> **Deferred scripts**
>
> A build-time script that starts with the line `// Deferred initializer.` stays compressed outside the heap. A later setup script captures `globalThis.__zembedScript` and calls it with the deferred script's index to run it in a cell.
