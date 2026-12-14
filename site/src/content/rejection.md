# Rejection

Use `reject` to send a deliberate error message to a waiting guest. The guest can catch the resulting exception just like a rejected JavaScript promise.

Pass only messages the script may read. An uncaught rejection can fail the cell.

**Example: handle a refused lookup.**

```js
// Let the guest recover from a refused call.
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

await using os = await Os.create({ programs: [javascript()] })
const request = os.js.spawn({
  source: `
    try { await tools.lookup('Ada') }
    catch (err) { text(err.message) }
  `,
})
try {
  const call = request.state.pending[0]
  if (call?.type !== 'tool') throw Error()
  const state = request.reject({
    id: call.id, message: 'Unavailable',
  })
  console.log(state.events)
} finally {
  request.close()
}
```

```zig
// Send a public message to the guest.
var cell = try os.js.spawn(.{
    .source = "try { await tools.lookup('Ada') } catch (e) { text(e.message) }",
});
defer cell.deinit();
try cell.reject(.{ .id = cell.state().pending[0].id, .message = "Unavailable" });
std.debug.print("{s}\n", .{cell.state().events[0].output.text});
```

```rust
// Reject only the outstanding call.
let mut cell = os.js.spawn(zembed::SpawnOptions {
    source: "try { await tools.lookup('Ada') } catch (e) { text(e.message) }",
    ..Default::default()
})?;
let id = cell.state().pending.first().ok_or("Expected lookup")?.id();
assert_eq!(cell.reject(id, "Unavailable")?.status, zembed::Status::Done);
```

The guest catches the error, emits `Unavailable` and completes.

> **Arguments**
>
> A call with no argument sets `omitted` to true. A call with an explicit `null` has a null input without that flag. Inspect the manual call record when the distinction matters.
