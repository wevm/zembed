# Snapshots and restore

For ordinary recovery, save a [checkpoint](#manual) at a wait from `next()`. It keeps the pending calls, output, limits and workspace identity together. A raw snapshot copies one JavaScript realm. It cannot represent a live JavaScript, shell or Python child.

`cell.snapshot()` returns the bytes for a standalone cell or a manual turn. `session.snapshot()` also works while the session is idle. The snapshot keeps pending promises, variables, the stack, the [context](#inputs) and the remaining fuel budget. It stays valid after the original cell closes.

`sandbox.js.restore({ snapshot })` resumes a standalone cell, and `sandbox.js.session.restore({ snapshot })` resumes a session. A restored waiting cell lists its outstanding calls in `pending` without emitting them again as events. Match each call to its original ID before answering it.

A restored paused cell can show empty `events` and `pending`. Call `proceed()` until the next wait reveals any call from before the pause.

**Restore through the view that should own the cell.** A snapshot holds no host authority. The restoring sandbox or scope supplies the file roots, variables and tools. To narrow a restored cell, restore it through `scope({ permissions })`.

**Restore with the release that wrote the snapshot.** A snapshot moves between the TypeScript, Zig, Rust and Swift SDKs. Restore refuses a snapshot from another build or image with `stale-snapshot` (`error.StaleSnapshot`, `Error::StaleSnapshot`, `HostError.staleSnapshot`), so keep that build until every waiting cell settles. Damaged bytes fail with `invalid-snapshot`. To outlive a release, keep a deterministic cell's [answers](#manual) and replay them.

The TypeScript `restore` takes `limits` and Rust `restore_with_limits` takes `Limits`, to restrict the saved budget or choose the heap size.

**Example: approve a refund after restore.** The original cell closes while it waits, and the restored copy receives the approval.

```ts
// Save a waiting cell, close it, and answer its call after restore.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const original = sandbox.js.spawn(
  `text(await tools.approve('refund 1042'))`,
)
const snapshot = original.snapshot() // [!code highlight]
original.close()

const resumed = sandbox.js.restore({ snapshot }) // [!code highlight]
const call = resumed.state.pending[0]!

const state = resumed.resolve({ id: call.id, value: 'approved' })
console.log(state.status, state.events)
// ok [{ text: 'approved', type: 'text' }]
```

```zig
// Save a waiting cell, close it, and answer its call after restore.
var bytes: std.Io.Writer.Allocating = .init(init.gpa);
defer bytes.deinit();
{
    var original = try sandbox.js.spawn(
        "text(await tools.approve('refund 1042'))",
        .{},
    );
    defer original.deinit();
    try original.snapshot(&bytes.writer); // [!code highlight]
}

var resumed = try sandbox.js.restore(bytes.written()); // [!code highlight]
defer resumed.deinit();
const call = resumed.state().pending[0];

try resumed.resolve(.{ .id = call.id, .value = "\"approved\"" });
std.debug.print("{s}\n", .{resumed.state().events[0].output.text});
// approved
```

```rust
// Save a waiting cell, close it, and answer its call after restore.
use zembed::{Event, Output};
let mut original = sandbox
    .js
    .spawn("text(await tools.approve('refund 1042'))")?;
let bytes = original.snapshot()?; // [!code highlight]
drop(original);

let mut resumed = sandbox.js.restore(&bytes)?; // [!code highlight]
let id = resumed.state().pending[0].id();

let state = resumed.resolve(id, "approved")?;
assert_eq!(
    state.events,
    [Event::Output(Output::Text("approved".into()))]
);
```

```swift
// Save a waiting cell, release it, then answer after restore.
// [!code highlight:3]
let bytes = try sandbox.js
  .spawn("text(await tools.approve('refund 1042'))")
  .snapshot()

let resumed = try sandbox.js.restore(bytes) // [!code highlight]
let id = resumed.state.pending[0].id

let state = try resumed.resolve(id, "approved")
precondition(state.events == [.output(.text("approved"))])
```

The restored cell still waits on `approve`. After the answer it emits `approved` and ends with `ok`.

> **Checkpoint**
>
> A snapshot needs a `paused` or `waiting` cell, or an idle session. Store the bytes with the host's journal of external calls, as [Recovery](#recovery) describes.
