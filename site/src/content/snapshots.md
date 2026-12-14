# Snapshots

`cell.snapshot()` copies a paused or waiting computation into an independent byte array. The snapshot retains pending promises, variables, the stack and the remaining budget. Closing the original cell does not invalidate the copy.

Authorize each manual request before dispatch.

**Example: save a pending lookup.**

```js
// Save the cell before the lookup returns.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const cell = sandbox.js.spawn({
  source: `text(await tools.lookup('Ada'))`,
})
const snapshot = (() => {
  try {
    if (cell.state.status !== 'waiting')
      throw Error('Expected a wait')
    console.log(cell.state.pending)
    return cell.snapshot()
  } finally {
    cell.close()
  }
})()
console.log(snapshot.byteLength)
```

```zig
// Capture the wait in a host buffer.
var cell = try sandbox.js.spawn(.{
    .source = "text(await tools.lookup('Ada'))",
});
defer cell.deinit();
var bytes: std.Io.Writer.Allocating = .init(init.gpa);
defer bytes.deinit();
try cell.snapshot(&bytes.writer);
std.debug.print("{d}\n", .{bytes.written().len});
```

```rust
// Save the request without answering it.
let mut cell = sandbox.js.spawn("text(await tools.lookup('Ada'))")?;
assert_eq!(cell.state().status, zembed::Status::Waiting);
let bytes = cell.snapshot()?;
assert!(!bytes.is_empty());
```

The pending call names `lookup` and carries the input `Ada`. The host saves the computation without dispatching the call.

> **Checkpoint**
>
> Take a snapshot only at `paused` or `waiting`. Use `Uint8Array` bytes directly in a binary store. Keep host-side records with them.
