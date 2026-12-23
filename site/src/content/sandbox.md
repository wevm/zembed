# Create a sandbox

`Sandbox.create()` returns the owner of a new sandbox with JavaScript and a filesystem in `/work`.

```mermaid
flowchart LR
  create["Sandbox.create()"] --> owner["Owner"]
  owner -->|"scope"| view["View"]
  owner -->|"close"| closed["Runs, views<br/>and cells end"]
```

Only the owner closes the sandbox, starts a session or restores a snapshot. Pass a [view](#scopes) to code that runs tools. Closing the owner stops active runs and ends every view, session and cell.

**Example: inspect a worker's access.** The owner caps the heap, and a view lowers the fuel. `capabilities` reports what the view reaches.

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
let sandbox = try await Sandbox.create(Create(memoryBytes: 8 << 20))

let worker = try sandbox.scope(Scope(fuel: 100_000)) // [!code highlight]

let limits = try worker.capabilities()
print(limits.fuel, limits.memoryBytes) // 100000 8388608
```

Each worker run gets at most 100,000 fuel units and the owner's 8 MiB heap.

> **One owner**
>
> Views share the owner's files and tools. Without a [store](#persistence), closing the owner discards the files.
