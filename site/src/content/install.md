# Getting started

Create a sandbox and call `sandbox.js.exec` to run a script. The script calls `text` to send a result back to the application.

For the next task, [register a program](#programs), [restrict a view](#permissions) or [set resource limits](#fuel). To update an existing application, follow the [migration guide](#migration).

**Example: run JavaScript.** Install the SDK for Node.js 24 or later, or follow the [Zig](#zig) or [Rust](#rust) setup for a native host.

```sh
npm i zembed
```

Save the JavaScript example as `main.mjs` and run `node main.mjs`.

```js
// Run one module and read its output.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const result = await sandbox.js.exec({ source: 'text(6 * 7)' })
console.log(result.status, result.output)
```

```zig
// The host supplies the allocator and I/O.
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{});
    defer sandbox.deinit();
    var result = try sandbox.js.exec(.{ .source = "text(6 * 7)" });
    defer result.deinit();
    std.debug.print("{s} {s}\n", .{ @tagName(result.status), result.output[0].text });
}
```

```rust
// Await the run on the application's executor.
use zembed::{Sandbox, sandbox};

async fn run() -> Result<(), sandbox::HostError> {
    let sandbox = Sandbox::new()?;
    let result = sandbox.js.exec("text(6 * 7)").await?;
    assert_eq!(result.status, sandbox::Outcome::Exited(0));
    assert_eq!(result.output, [zembed::Output::Text("42".into())]);
    Ok(())
}
```

The [receipt](#errors) reports `exited` with one text item, `42`. Each host releases the sandbox when the example ends.

> **Host and program**
>
> The host language and the installed program are independent choices. The [Zig](#zig), [Rust](#rust) and TypeScript SDKs can all run the same JavaScript source.
