# Getting started

Install one SDK, create a runtime and run a script that sends its answer back with `text`.

TypeScript needs Node.js 23.6, or 24 for `await using`. Zig needs Zig 0.17.1 on `PATH`. Rust links a [prebuilt core](#rust-sdk), and Swift needs Swift 6 and Xcode 16.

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

**Example: total an order.** Each program runs one script that adds two prices.

```ts
// Run one script. Save as main.ts and run `node main.ts`.
import { Runtime } from 'zembed'

await using runtime = await Runtime.create()

// [!code highlight:3]
const result = await runtime.js.exec(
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
    var runtime = try sdk.Runtime.create(init.gpa, init.io, .{});
    defer runtime.deinit();

    // [!code highlight:4]
    var result = try runtime.js.exec(
        "const prices = [12, 30]; text(prices[0] + prices[1])",
        .{},
    );
    defer result.deinit();
    std.debug.print("{s}\n", .{result.output[0].text}); // 42
}
```

```rust
// Run one script on the application's executor.
use zembed::{Runtime, runtime};

async fn run() -> Result<(), Box<dyn std::error::Error>> {
    let runtime = Runtime::new()?;

    // [!code highlight:6]
    let result = runtime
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

let runtime = try await Runtime.create()

// [!code highlight:2]
let result = try await runtime.js.exec(
  "const prices = [12, 30]; text(prices[0] + prices[1])")
precondition(result.output == [.text("42")])
```

The [result](#errors) reports `ok` with one text item, `42`.

**Later tabs run inside these programs.** Zig tabs run inside this `main`, Rust tabs inside `run`, and Swift tabs in `main.swift`. Each assumes this `runtime` unless it creates its own.

> **Host and guest**
>
> The application is the host and the script is the guest. All four SDKs run the same guest source.
