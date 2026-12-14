# Machine and owner

The OS controls access, resource limits and shutdown. Each installed program defines how to run code. In `os.js.exec`, `os` owns the machine, `js` selects the JavaScript program and `exec` runs one module.

`Os.create` returns the owner. Keep it in the application and pass a [view](#permissions) to code that only needs to run a program. A view shares the machine’s lifetime. Closing the owner invalidates every view.

Only the owner can start a session, restore a checkpoint or shut down the machine. `capabilities` lists languages and host tools. It does not list [private files](#files) or their grants.

**Default programs.** `Os.create()` installs JavaScript and private files. Each explicit registration replaces its matching default. An empty list at creation keeps both defaults. Register each program at most once. Guest code gains no tools or file access from the defaults.

**Lite.** `Os.create` from `zembed/lite`, Zig `Os.createLite` and Rust `Os::create_lite` install only explicit registrations. An empty list installs nothing. The [files example](#files) uses Lite to avoid starting an interpreter.

**Example: inspect a worker’s access.**

```js
// Inspect the machine before sharing it with a worker.
import { Os } from 'zembed'

await using os = await Os.create({
  limits: { memoryBytes: 8 << 20 },
})
const worker = os.scope({ limits: { fuel: 100_000 } })
console.log(worker.capabilities)
```

```zig
// Create a machine in main, as in Getting started.
var os = try sdk.Os.create(init.gpa, init.io, .{
    .limits = .{ .memory_bytes = 8 << 20 },
});
defer os.deinit();
const worker = try os.scope(.{ .limits = .{ .fuel = 100_000 } });
std.debug.assert(worker.capabilities.host_tools.len == 0);
std.debug.print("{s}\n", .{worker.capabilities.languages[0]});
```

```rust
// Restrict the worker without changing the owner.
let os = Os::create(os::Create::default().memory_bytes(8 << 20))?;
let worker = os.scope(os::Scope::default().fuel(100_000))?;
assert!(worker.capabilities().host_tools.is_empty());
```

The worker reports `languages: ['js']` and `hostTools: []`. Each run inherits the machine’s 8 MiB heap ceiling and the worker’s 100,000 fuel limit.

> **Restricting a machine**
>
> On a [view or run](#permissions), an empty program list always disables all programs.
