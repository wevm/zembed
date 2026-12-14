# Machine and owner

The OS controls access, resource limits and shutdown. Each installed program defines how to run code. In `os.js.exec`, `os` owns the machine, `js` selects the JavaScript program and `exec` runs one module.

`Os.create` returns the owner. Keep it in the application and pass a [view](#permissions) to code that only needs to run a program. A view shares the machine’s lifetime. Closing the owner invalidates every view.

Only the owner can start a session, restore a checkpoint or shut down the machine. The `capabilities` property lists the languages and host tools available to an owner or view.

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

`Os.create()` installs JavaScript and a private filesystem. A [store](#stores) keeps `/work` across owners. Configuring [JavaScript](#cells) replaces its default and keeps the filesystem. Guest code gains no tools or file access from the defaults.

> **Explicit programs**
>
> To install only the listed programs, use `Os.create` from `zembed/lite`, Zig `Os.createLite` or Rust `Os::create_lite`. An empty program list on a view or run always disables all programs.
