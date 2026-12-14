# Getting started

The application that runs an agent is its **harness**. The harness calls `Os.create` to create a machine inside the application. It chooses the programs, connects them to host tools and sets limits on memory and computation.

One machine can serve many tasks. The harness keeps the [owner](#os) and gives each task a [view](#permissions) of the machine. A view can remove tools or lower limits. It cannot grant access the owner withheld.

**Example: run JavaScript.** Install the SDK for Node.js 24 or later, or follow the [Zig](#zig) or [Rust](#rust) setup for a native host.

```sh
# Install the TypeScript SDK with Node.js 24 or later.
npm install zembed@0.7.4
```

Save the JavaScript example as `main.mjs` and run `node main.mjs`.

```js
// Run one module and read its output.
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

await using os = await Os.create({ programs: [javascript()] })
const result = await os.js.exec({ source: 'text(6 * 7)' })
console.log(result.status, result.output)
```

```zig
// The host supplies the allocator and I/O.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var os = try sdk.Os.create(init.gpa, init.io, .{
        .programs = .{sdk.javascript(.{})},
    });
    defer os.deinit();
    var result = try os.js.exec(.{ .source = "text(6 * 7)" });
    defer result.deinit();
    std.debug.print("{s} {s}\n", .{ @tagName(result.status), result.output[0].text });
}
```

```rust
// Await the run on the application's executor.
use zembed::{Os, os};

async fn run() -> Result<(), os::HostError> {
    let os = Os::create(os::Create::default())?;
    let result = os.js.exec(os::Exec {
        source: "text(6 * 7)",
        ..Default::default()
    }).await?;
    assert_eq!(result.status, os::Outcome::Exited(0));
    assert_eq!(result.output, [zembed::Output::Text("42".into())]);
    Ok(())
}
```

The [receipt](#errors) reports `exited` with one text item, `42`. Each host releases the machine when the example ends.

> **Host and program**
>
> The host language and the installed program are independent choices. The [Zig](#zig), [Rust](#rust) and TypeScript SDKs can all run the same JavaScript source.
