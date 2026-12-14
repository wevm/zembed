# Settle a pending call

`sandbox.js.spawn` starts a standalone cell. `session.spawn` starts a turn in an existing realm. Both return a live cell synchronously. Inspect `cell.state` after every operation.

In a manual cell, `tools` creates requests for the host to settle. No registered program runs automatically. Match the name and input, then use the pending ID to `resolve` the call or [reject it](#rejection).

![Inspect each stop. Proceed after a pause, settle a call at a wait, or release the finished cell.](/states.svg)

|Status|Next action|
|---|---|
|paused|Call `proceed()` for another slice or take a snapshot.|
|waiting|Read `pending`. Resolve or reject one outstanding operation, or take a snapshot.|
|done|Consume the final events and close the cell.|
|failed|Read `error.message` and the optional stack. Close the cell.|

`events` describes the new effects at this stop. `pending` describes work still outstanding at a wait. An older call can remain pending without appearing in the latest events.

A pause carries no report. Continue to the next wait before deciding that an earlier pending call disappeared. Always close manual cells, including on error.

**Example: answer an approval request in a session.**

```js
// Resume an approval inside a session, then start a new turn.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const session = sandbox.js.session.create()
try {
  const turn = session.spawn({
    source: 'globalThis.approved = await tools.approve(42)',
  })
  try {
    const call = turn.state.pending[0]
    if (call?.type !== 'tool' || call.name !== 'approve')
      throw Error('Expected approval')
    const end = turn.resolve({ id: call.id, value: call.input === 42 })
    if (end.status !== 'done') throw Error(end.status)
  } finally {
    turn.close()
  }
  console.log((await session.exec({ source: 'text(approved)' })).output)
} finally {
  session.close()
}
```

```zig
// A turn borrows its session.
var session = try sandbox.js.session.create(.{});
defer session.deinit();
{
    var turn = try session.spawn(.{
        .source = "globalThis.approved = await tools.approve(42)",
    });
    defer turn.deinit();
    const call = turn.state().pending[0];
    if (!std.mem.eql(u8, call.tool, "approve")) return error.Unexpected;
    const ok = std.mem.eql(u8, call.input, "42");
    try turn.resolve(.{ .id = call.id, .value = if (ok) "true" else "false" });
}
var next = try session.exec(.{ .source = "text(approved)" });
defer next.deinit();
std.debug.print("{s}\n", .{next.output[0].text});
```

```rust
// Drop the turn before borrowing the session again.
use zembed::Call;
let mut session = sandbox.js.new_session()?;
let mut turn = session.spawn("globalThis.approved = await tools.approve(42)")?;
let [Call::Tool { id, tool, input, .. }] = turn.state().pending.as_slice()
    else { return Err("Expected approval".into()); };
assert_eq!(tool, "approve");
turn.resolve(*id, input == 42)?;
drop(turn);
let mut next = session.spawn("text(approved)")?;
assert_eq!(next.drain_events().count(), 1);
```

The next turn emits `true`. The manual host answered the call directly. No registered handler ran. For a decision that outlives the worker, save `session.snapshot()` at the wait and answer through the restored session’s `current` cell.

> **Ownership**
>
> `close()` releases the cell. Repeated closes have no effect. Closing an unfinished session turn discards the session. Save a session checkpoint first.
