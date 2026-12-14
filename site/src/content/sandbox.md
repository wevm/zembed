# Create a sandbox

Call `Sandbox.create()` to start with a private `/work` directory and JavaScript. Run one module with `sandbox.js.exec`.

`Sandbox.create` returns the owner. Keep it in the application and pass a [view](#permissions) to code that only needs to run a program. Closing the owner invalidates every view. Revoke an individual view to end access sooner.

Only the owner can start a session, restore a checkpoint or shut down the sandbox. Inspect `capabilities` before sharing a view.

`languages` lists interpreters and `programs` lists custom programs. `limits` reports the effective ceilings. In TypeScript, `cwd` and `permissions` appear only when the view includes `fs`.

**Example: inspect a worker’s access.**

```js
// Inspect the sandbox before sharing it with a worker.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create({
  limits: { memoryBytes: 8 << 20 },
})
const worker = sandbox.scope({ limits: { fuel: 100_000 } })
console.log(worker.capabilities.cwd, worker.capabilities.permissions, worker.capabilities.limits)
```

```zig
// Create a sandbox in main, as in Getting started.
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .limits = .{ .memory_bytes = 8 << 20 },
});
defer sandbox.deinit();
const worker = try sandbox.scope(.{ .limits = .{ .fuel = 100_000 } });
std.debug.assert(worker.capabilities.programs.len == 0);
std.debug.print("{s}\n", .{worker.capabilities.languages[0]});
```

```rust
// Restrict the worker without changing the owner.
let sandbox = Sandbox::create(sandbox::Create::default().memory_bytes(8 << 20))?;
let worker = sandbox.scope(sandbox::Scope::default().fuel(100_000))?;
assert!(worker.capabilities().programs.is_empty());
```

The worker starts in `/work` with read and write access to that private directory. Each run inherits the sandbox’s 8 MiB heap ceiling and the worker’s 100,000 fuel limit.

`Sandbox.create()` installs JavaScript and a private filesystem. A [store](#stores) keeps `/work` across owners. Configuring [JavaScript](#cells) replaces its default and keeps the filesystem. Guests can use [private text files](#programs) without access to host files.

> **Explicit programs**
>
> To install only the listed programs, use `Sandbox.create` from `zembed/lite`, Zig `Sandbox.createLite` or Rust `Sandbox::create_lite`. An empty program list on a view or run always disables all programs.
