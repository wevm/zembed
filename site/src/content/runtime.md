# Create a runtime

`Runtime.create()` returns the owner of a new runtime with JavaScript and a filesystem in `/work`.

```mermaid
flowchart LR
  create["Runtime.create()"] --> owner["Owner"]
  owner -->|"scope"| view["View"]
  owner -->|"close"| closed["Runs, views<br/>and cells end"]
```

Only the owner closes the runtime, starts a session or restores a snapshot. Pass a [view](#scopes) to code that runs tools. Closing the owner stops active runs and ends every view, session and cell.

**Example: inspect a worker's access.** The owner caps the heap, and a view lowers the fuel. `capabilities` reports what the view reaches.

```ts
// Read the grants a view inherits before passing it to a worker.
import { Runtime } from 'zembed'

await using runtime = await Runtime.create({
  limits: { memoryBytes: 8 << 20 },
})

const worker = runtime.scope({ limits: { fuel: 100_000 } }) // [!code highlight]
console.log(worker.capabilities.limits)
// { fuel: 100000, memoryBytes: 8388608 }
```

```zig
// Read the grants a view inherits before passing it to a worker.
var runtime = try sdk.Runtime.create(init.gpa, init.io, .{
    .limits = .{ .memory_bytes = 8 << 20 },
});
defer runtime.deinit();

// [!code highlight:3]
const worker = try runtime.scope(.{
    .limits = .{ .fuel = 100_000 },
});
const limits = worker.capabilities.limits;

std.debug.print("{d} {d}\n", .{ limits.fuel, limits.memory_bytes });
// 100000 8388608
```

```rust
// Read the grants a view inherits before passing it to a worker.
let runtime = Runtime::create(
    runtime::Create::default().memory_bytes(8 << 20),
)?;

// [!code highlight:2]
let worker =
    runtime.scope(runtime::Scope::default().fuel(100_000))?;

println!("{:?}", worker.capabilities().limits);
// Limits { fuel: Some(100000), memory_bytes: Some(8388608) }
```

```swift
// Read the grants a view inherits before passing it to a worker.
let runtime = try await Runtime.create(Create(memoryBytes: 8 << 20))

let worker = try runtime.scope(Scope(fuel: 100_000)) // [!code highlight]

let limits = try worker.capabilities()
print(limits.fuel, limits.memoryBytes) // 100000 8388608
```

Each worker run gets at most 100,000 fuel units and the owner's 8 MiB heap.

> **One owner**
>
> Views share the owner's files and tools. Without a [store](#persistence), closing the owner discards the files.
