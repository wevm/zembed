# Snapshots and restore

A snapshot copies a paused or waiting cell into bytes that a harness can store and resume later, in another process or on another host. The harness can answer a call long after the original cell closed.

`cell.snapshot()` returns the bytes for a standalone cell or a manual turn. `session.snapshot()` also works while the session is idle. The snapshot keeps pending promises, variables, the stack, the [context](#inputs) and the remaining fuel budget. It stays valid after the original cell closes.

`sandbox.js.restore({ snapshot })` resumes a standalone cell, and `sandbox.js.session.restore({ snapshot })` resumes a session. A restored waiting cell lists its outstanding calls in `pending` without emitting them again as events. Match each call to its original ID before answering it.

A restored paused cell can show empty `events` and `pending`. Call `proceed()` until the next wait reveals any call from before the pause.

**Rebind grants only from a trusted journal.** A snapshot holds no host authority. A plain native `restore` drops the file roots. Zig `restoreScoped(bytes, grants)` and Rust `restore_scoped(bytes, limits, grants)` under the `web` feature rebind them. Take those grants from the application's authenticated records, never from the snapshot.

The TypeScript `restore` takes `limits` and Rust `restore_with_limits` takes `Limits`, to restrict the saved budget or choose the heap size.

**Example: answer a call after restore.**

```ts
// Save a waiting cell, close it, and answer its call in a restored cell.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const original = sandbox.js.spawn(`text(await tools.lookup('Ada'))`)
const [id, snapshot] = (() => {
  try {
    return [original.state.pending[0]?.id, original.snapshot()] as const
  } finally {
    original.close()
  }
})()
const resumed = sandbox.js.restore({ snapshot })
try {
  const call = resumed.state.pending[0]
  if (call?.type !== 'tool' || call.id !== id || call.name !== 'lookup' || call.input !== 'Ada')
    throw Error('Expected the original lookup')
  console.log(resumed.state.events, resumed.resolve({ id: call.id, value: 42 }).events)
} finally {
  resumed.close()
}
```

```zig
// Save a waiting cell, close it, and answer its call in a restored cell.
var bytes: std.Io.Writer.Allocating = .init(init.gpa);
defer bytes.deinit();
const id = save: {
    var cell = try sandbox.js.spawn("text(await tools.lookup('Ada'))", .{});
    defer cell.deinit();
    try cell.snapshot(&bytes.writer);
    break :save cell.state().pending[0].id;
};
var resumed = try sandbox.js.restore(bytes.written());
defer resumed.deinit();
const call = resumed.state().pending[0];
if (call.id != id) return error.Unexpected;
if (!std.mem.eql(u8, call.tool, "lookup")) return error.Unexpected;
if (!std.mem.eql(u8, call.input, "\"Ada\"")) return error.Unexpected;
try resumed.resolve(.{ .id = call.id, .value = "42" });
std.debug.print("{s}\n", .{resumed.state().events[0].output.text});
```

```rust
// Save a waiting cell, close it, and answer its call in a restored cell.
let mut cell = sandbox.js.spawn("text(await tools.lookup('Ada'))")?;
let id = cell.state().pending.first().ok_or("Expected a lookup")?.id();
let bytes = cell.snapshot()?;
drop(cell);
let mut resumed = sandbox.js.restore(&bytes)?;
assert!(resumed.state().events.is_empty());
let [zembed::Call::Tool { id: pending, tool, input, .. }] = resumed.state().pending.as_slice() else {
    return Err("Expected the original lookup".into());
};
assert_eq!((*pending, tool.as_str()), (id, "lookup"));
assert_eq!(input, "Ada");
let state = resumed.resolve(id, 42)?;
assert_eq!(state.events, [zembed::Event::Output(zembed::Output::Text("42".into()))]);
```

The restored cell reports no new events and one pending `lookup` call with the original ID. After the answer it emits `42` and ends with `ok`.

> **Checkpoint**
>
> A snapshot needs a `paused` or `waiting` cell, or an idle session. Store the bytes with the host's journal of external calls, as [Recovery](#recovery) describes.
