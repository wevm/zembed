# Getting started

Install one SDK, create a sandbox and run a script. The script calls `text` to send its answer back to the application.

The three SDKs share one release. TypeScript needs Node.js 23.6 or later, and Node.js 24 for `await using`. The Zig and Rust SDKs build the engine with Zig 0.17.1, so Zig must be on `PATH`.

```sh
# TypeScript.
npm install zembed

# Zig. Then import the dependency's `sdk` module into the executable.
zig fetch --save git+https://github.com/wevm/zembed.git

# Rust.
cargo add --git https://github.com/wevm/zembed zembed
```

**Example: total an order.** Each program creates a sandbox and runs one script that adds two prices. The script returns its answer through `text`.

```ts
// Run one script. Save as main.ts and run `node main.ts`.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()

const source =
  'const prices = [12, 30]; text(prices[0] + prices[1])'
const result = await sandbox.js.exec(source) // [!code highlight]
console.log(result.status, result.output)
```

```zig
// Run one script. The host supplies the allocator and I/O.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{});
    defer sandbox.deinit();

    const source = "const prices = [12, 30]; text(prices[0] + prices[1])";
    var result = try sandbox.js.exec(source, .{}); // [!code highlight]
    defer result.deinit();
    std.debug.print("{s}\n", .{result.output[0].text});
}
```

```rust
// Run one script on the application's executor.
use zembed::{Sandbox, sandbox};

async fn run() -> Result<(), Box<dyn std::error::Error>> {
    let sandbox = Sandbox::new()?;

    let source =
        "const prices = [12, 30]; text(prices[0] + prices[1])";
    let result = sandbox.js.exec(source).await?; // [!code highlight]
    assert_eq!(result.output, [zembed::Output::Text("42".into())]);
    Ok(())
}
```

The [result](#errors) reports `ok` with one text item, `42`. Each program closes the sandbox when it ends.

The Zig tabs on later pages run inside this `main`, and the Rust tabs inside this `run` function. Both assume a `sandbox` created as above unless the example creates its own.

Next, [register a custom tool](#custom-tools), [grant permissions](#permissions) or [set resource limits](#limits).

> **Host and guest**
>
> The application is the host and the script is the guest. All three SDKs run the same guest source.
