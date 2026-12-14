# Restore

Restore the saved bytes. The waiting cell lists its outstanding calls without emitting them again as new events. Verify the operation and match the answer to the original ID.

Restoring a paused cell can yield empty `events` and `pending` arrays. Call `proceed()` to resume computation. A later wait can reveal an outstanding call from before the pause. Follow the [state table](#states) until a terminal status arrives.

For a cell or session, Zig accepts `restoreScoped(bytes, grants)`. Rust accepts `restore_scoped(bytes, limits, grants)` with the `web` feature. Without it, omit the grants argument. Rust also offers `restore_with_limits(bytes, limits)` on `os.js` for a standalone cell.

Explicit native grants inherit omitted fields from the program. Rebuild restrictions from the authenticated journal. A plain native `restore` removes path and environment grants and disables the byte source.

**Example: resolve a lookup after restore.**

```js
// Supply the answer to the original call.
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

await using os = await Os.create({ programs: [javascript()] })
const original = os.js.spawn({ source: `text(await tools.lookup('Ada'))` })
const snapshot = (() => {
  try {
    return original.snapshot()
  } finally {
    original.close()
  }
})()
const resumed = os.js.restore({ snapshot })
try {
  const call = resumed.state.pending[0]
  if (call?.type !== 'tool' ||
      call.name !== 'lookup' || call.input !== 'Ada')
    throw Error('Expected lookup')
  const state = resumed.resolve({
    id: call.id, value: 42,
  })
  console.log(state.status, state.events)
} finally {
  resumed.close()
}
```

```zig
// Match the restored request before supplying its answer.
var bytes: std.Io.Writer.Allocating = .init(init.gpa);
defer bytes.deinit();
{
    var cell = try os.js.spawn(.{ .source = "text(await tools.lookup('Ada'))" });
    defer cell.deinit();
    try cell.snapshot(&bytes.writer);
}
var resumed = try os.js.restore(bytes.written());
defer resumed.deinit();
const call = resumed.state().pending[0];
if (!std.mem.eql(u8, call.tool, "lookup")) return error.Unexpected;
if (!std.mem.eql(u8, call.input, "\"Ada\"")) return error.Unexpected;
try resumed.resolve(.{ .id = call.id, .value = "42" });
std.debug.print("{s}\n", .{resumed.state().events[0].output.text});
```

```rust
// Check both the operation and its input.
let mut cell = os.js.spawn(zembed::SpawnOptions {
    source: "text(await tools.lookup('Ada'))", ..Default::default()
})?;
let bytes = cell.snapshot()?;
drop(cell);
let mut resumed = os.js.restore(&bytes)?;
let [zembed::Call::Tool { id, tool, input, .. }] = resumed.state().pending.as_slice()
    else { return Err("Expected lookup".into()); };
assert_eq!(tool, "lookup");
assert_eq!(input, "Ada");
assert_eq!(resumed.resolve(*id, 42)?.status, zembed::Status::Done);
```

The cell emits `42` and stops with `done`.

> **Fresh grants**
>
> Supply the required workspace and network grants again at restore. The snapshot does not authorize host access.
