# Snapshots and restore

A snapshot copies a paused or waiting cell into bytes that a harness can store and resume later, in another process or on another host. The harness can answer a call long after the original cell closed.

`cell.snapshot()` returns the bytes for a standalone cell or a manual turn. `session.snapshot()` also works while the session is idle. The snapshot keeps pending promises, variables, the stack, the [context](#inputs) and the remaining fuel budget. It stays valid after the original cell closes.

`sandbox.js.restore({ snapshot })` resumes a standalone cell, and `sandbox.js.session.restore({ snapshot })` resumes a session. A restored waiting cell lists its outstanding calls in `pending` without emitting them again as events. Match each call to its original ID before answering it.

A restored paused cell can show empty `events` and `pending`. Call `proceed()` until the next wait reveals any call from before the pause.

**Restore through the view that should own the cell.** A snapshot holds no host authority. The restoring sandbox or scope supplies the file roots, variables and tools. To narrow a restored cell, restore it through `scope({ permissions })`.

The TypeScript `restore` takes `limits` and Rust `restore_with_limits` takes `Limits`, to restrict the saved budget or choose the heap size.

**Example: answer a call after restore.**

```ts
// Save a waiting cell, close it, and answer its call after restore.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const original = sandbox.js.spawn(`text(await tools.lookup('Ada'))`)
const id = original.state.pending[0]?.id
const snapshot = original.snapshot() // [!code highlight]
original.close()

const resumed = sandbox.js.restore({ snapshot }) // [!code highlight]
const call = resumed.state.pending[0]
if (call?.type !== 'tool' || call.id !== id)
  throw Error('Expected the original lookup')
console.log(resumed.state.events, call.name, call.input)

const state = resumed.resolve({ id: call.id, value: 42 })
console.log(state.status, state.events)
```

```zig
// Save a waiting cell, close it, and answer its call after restore.
var bytes: std.Io.Writer.Allocating = .init(init.gpa);
defer bytes.deinit();
const source = "text(await tools.lookup('Ada'))";
const id = save: {
    var cell = try sandbox.js.spawn(source, .{});
    defer cell.deinit();
    try cell.snapshot(&bytes.writer); // [!code highlight]
    break :save cell.state().pending[0].id;
};

var resumed = try sandbox.js.restore(bytes.written()); // [!code highlight]
defer resumed.deinit();
const call = resumed.state().pending[0];
try std.testing.expectEqual(id, call.id);
try std.testing.expectEqualStrings("lookup", call.tool);
try std.testing.expectEqualStrings("\"Ada\"", call.input);

try resumed.resolve(.{ .id = call.id, .value = "42" });
std.debug.print("{s}\n", .{resumed.state().events[0].output.text});
```

```rust
// Save a waiting cell, close it, and answer its call after restore.
use zembed::{Call, Event, Output, json};
let source = "text(await tools.lookup('Ada'))";
let mut cell = sandbox.js.spawn(source)?;
let id = cell.state().pending[0].id();
let bytes = cell.snapshot()?; // [!code highlight]
drop(cell);

let mut resumed = sandbox.js.restore(&bytes)?; // [!code highlight]
assert!(resumed.state().events.is_empty());
let lookup = Call::Tool {
    id,
    tool: "lookup".into(),
    input: json!("Ada"),
    omitted: false,
};
assert_eq!(resumed.state().pending, [lookup]);

let state = resumed.resolve(id, 42)?;
let output = Output::Text("42".into());
assert_eq!(state.events, [Event::Output(output)]);
```

The restored cell reports no new events and one pending `lookup` call with the original ID. After the answer it emits `42` and ends with `ok`.

> **Checkpoint**
>
> A snapshot needs a `paused` or `waiting` cell, or an idle session. Store the bytes with the host's journal of external calls, as [Recovery](#recovery) describes.
