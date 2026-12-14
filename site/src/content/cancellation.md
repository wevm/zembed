# Cancellation

Tie a request’s lifetime to a JavaScript `AbortSignal`, a Zig `Io` task or a Rust cancellation future. Other requests on the machine continue.

Use `AbortSignal.timeout` to set a deadline in milliseconds. Cancellation cannot undo a completed write.

Use `await os.close()` to stop all active runs and invalidate every view, session and cell. Closing twice is safe. `await using` calls it automatically.

**Example: cancel one run and reuse the machine.**

```js
// Stop one computation and reuse its machine.
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

await using os = await Os.create({ programs: [javascript()] })
const stop = new AbortController()
const run = os.js.exec({
  signal: stop.signal,
  source: 'for (;;) {}',
})
stop.abort()
console.log((await run).status)
console.log((await os.js.exec({ source: 'text(1)' })).status)
```

```zig
// Cancel the task rather than closing its owner.
var run = try init.io.concurrent(sdk.Os.JavaScript.exec, .{
    os.js, .{ .source = "for (;;) {}" },
});
if (run.cancel(init.io)) |receipt| {
    var result = receipt;
    defer result.deinit();
    std.debug.assert(result.status == .cancelled);
} else |err| if (err != error.Canceled) return err;
var next = try os.js.exec(.{ .source = "text(1)" });
defer next.deinit();
std.debug.assert(next.status == .exited);
```

```rust
// A ready future cancels only the first run.
let first = os.js.exec(os::Exec {
    cancel: Some(Box::pin(std::future::ready(()))),
    source: "for (;;) {}", ..Default::default()
}).await?;
assert_eq!(first.status, os::Outcome::Cancelled);
let next = os.js.exec(os::Exec {
    source: "text(1)", ..Default::default()
}).await?;
assert_eq!(next.status, os::Outcome::Exited(0));
```

The first request reports `cancelled` or propagates Zig’s `error.Canceled`. The second reports `exited`.

> **Session turns**
>
> Unlike a fresh run, a cancelled `session.exec` rejects with the abort reason. Restore a checkpoint before continuing an interrupted turn.
