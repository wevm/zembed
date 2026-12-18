# Getting started

Install one SDK, create a sandbox and run a script. The script calls `text` to send its answer back to the application.

The SDKs share one release. TypeScript needs Node.js 23.6 or later, and Node.js 24 for `await using`. The Zig SDK builds the engine with Zig 0.17.1, so Zig must be on `PATH`.

Swift needs Swift 6 and Xcode 16. Each release ships `Zembed.xcframework`, so Swift needs no Zig. The Rust crate of a tagged release links a [prebuilt core](#rust-sdk) for Linux, macOS and Windows, so Rust needs no Zig either.

```sh
# TypeScript.
npm install zembed

# Zig. Then import its `sdk` module into the executable.
zig fetch --save git+https://github.com/wevm/zembed.git

# Rust, with the tag of the latest release.
cargo add --git https://github.com/wevm/zembed --tag v0.34.1 zembed

# Swift. Add the package to Package.swift, then depend on its
# Zembed product.
# .package(url: "https://github.com/wevm/zembed", from: "0.25.12")
```

**Example: total an order.** Each program creates a sandbox and runs one script that adds two prices. The script returns its answer through `text`.

```ts
// Run one script. Save as main.ts and run `node main.ts`.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()

// [!code highlight:3]
const result = await sandbox.js.exec(
  'const prices = [12, 30]; text(prices[0] + prices[1])',
)
console.log(result.status, result.output)
// ok [{ text: '42', type: 'text' }]
```

```zig
// Run one script. The host supplies the allocator and I/O.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{});
    defer sandbox.deinit();

    // [!code highlight:4]
    var result = try sandbox.js.exec(
        "const prices = [12, 30]; text(prices[0] + prices[1])",
        .{},
    );
    defer result.deinit();
    std.debug.print("{s}\n", .{result.output[0].text}); // 42
}
```

```rust
// Run one script on the application's executor.
use zembed::{Sandbox, sandbox};

async fn run() -> Result<(), Box<dyn std::error::Error>> {
    let sandbox = Sandbox::new()?;

    // [!code highlight:6]
    let result = sandbox
        .js
        .exec(
            "const prices = [12, 30]; text(prices[0] + prices[1])",
        )
        .await?;
    assert_eq!(result.output, [zembed::Output::Text("42".into())]);
    Ok(())
}
```

```swift
// Run one script as top-level code in main.swift.
import Zembed

let sandbox = try await Sandbox.create()

// [!code highlight:2]
let result = try await sandbox.js.exec(
  "const prices = [12, 30]; text(prices[0] + prices[1])")
precondition(result.output == [.text("42")])
```

The [result](#errors) reports `ok` with one text item, `42`. Each program closes the sandbox when it ends.

The Zig tabs on later pages run inside this `main`, and the Rust tabs inside this `run` function. The Swift tabs run as top-level code in `main.swift`. Each assumes a `sandbox` created as above unless the example creates its own.

Next, [register a custom tool](#custom-tools), [grant permissions](#permissions) or [set resource limits](#limits).

> **Host and guest**
>
> The application is the host and the script is the guest. All four SDKs run the same guest source.
