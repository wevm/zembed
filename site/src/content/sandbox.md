# Create a sandbox

`Sandbox.create()` returns the owner of a new sandbox. The default sandbox installs JavaScript and a virtual filesystem that starts in `/work`.

The owner is the only handle that can close the sandbox, start a session or restore a snapshot. Keep it in the application. Pass a [view](#scopes) to code that only needs to run tools.

Closing the owner stops active runs and invalidates every view, session and cell. Closing twice is safe. In TypeScript, `await using` closes the sandbox when the block ends. In Zig, `defer sandbox.deinit()` closes and frees it. In Rust and Swift, `sandbox.close()` closes it.

`capabilities` reports what a sandbox or view can reach. `languages` lists interpreters, and `tools` lists custom tools in registration order. `limits`, `env` and `net` report the effective grants. `cwd` and `permissions` appear only when the view includes `fs`.

**Example: inspect a worker's access.** The owner caps the heap, and a view lowers the fuel ceiling.

```ts
// Read the grants a view inherits before passing it to a worker.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create({
  limits: { memoryBytes: 8 << 20 },
})

const worker = sandbox.scope({ limits: { fuel: 100_000 } }) // [!code highlight]
console.log(worker.capabilities.limits)
// { fuel: 100000, memoryBytes: 8388608 }
```

```zig
// Read the grants a view inherits before passing it to a worker.
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .limits = .{ .memory_bytes = 8 << 20 },
});
defer sandbox.deinit();

// [!code highlight:3]
const worker = try sandbox.scope(.{
    .limits = .{ .fuel = 100_000 },
});
const limits = worker.capabilities.limits;

std.debug.print("{d} {d}\n", .{ limits.fuel, limits.memory_bytes });
// 100000 8388608
```

```rust
// Read the grants a view inherits before passing it to a worker.
let sandbox = Sandbox::create(
    sandbox::Create::default().memory_bytes(8 << 20),
)?;

// [!code highlight:2]
let worker =
    sandbox.scope(sandbox::Scope::default().fuel(100_000))?;

println!("{:?}", worker.capabilities().limits);
// Limits { fuel: Some(100000), memory_bytes: Some(8388608) }
```

```swift
// Read the grants a view inherits before passing it to a worker.
// Swift has no capabilities() yet: a loop shows the worker's fuel.
let sandbox = try Sandbox.create(Create(memoryBytes: 8 << 20))

let worker = try sandbox.scope(Scope(fuel: 100_000)) // [!code highlight]
do {
  _ = try await worker.js.exec("while (true) {}")
} catch let RunError.limited(limit, _, _, _) {
  print(limit) // fuel
}
```

Each of the worker's runs gets at most 100,000 fuel units and the owner's 8 MiB heap.

Without a [store](#persistence), closing the owner discards the files. To choose exactly which tools a sandbox installs, see [Install tools](#install-tools).

> **One owner**
>
> Views share the owner's files and tools. Revoking a view ends its access without closing the owner or its siblings.
