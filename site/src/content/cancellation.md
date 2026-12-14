# Cancellation

Tie a request’s lifetime to a JavaScript `AbortSignal`, a Zig `Io` task or a Rust cancellation future. Other requests on the sandbox continue.

Use `AbortSignal.timeout` to set a deadline in milliseconds. Cancellation cannot undo a completed write.

Use `await sandbox.close()` to stop all active runs and invalidate every view, session and cell. Closing twice is safe. `await using` calls it automatically.

**Example: cancel one run and reuse the sandbox.**

```js
// Stop one computation and reuse its sandbox.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const stop = new AbortController()
const run = sandbox.js.exec({
  signal: stop.signal,
  source: 'for (;;) {}',
})
stop.abort()
console.log((await run).status)
console.log((await sandbox.js.exec({ source: 'text(1)' })).status)
```

```zig
// Cancel the task rather than closing its owner.
var run = try init.io.concurrent(sdk.Sandbox.JavaScript.exec, .{
    sandbox.js, .{ .source = "for (;;) {}" },
});
if (run.cancel(init.io)) |receipt| {
    var result = receipt;
    defer result.deinit();
    std.debug.assert(result.status == .cancelled);
} else |err| if (err != error.Canceled) return err;
var next = try sandbox.js.exec(.{ .source = "text(1)" });
defer next.deinit();
std.debug.assert(next.status == .exited);
```

```rust
// A ready future cancels only the first run.
let first = sandbox.js.exec(sandbox::Exec::from("for (;;) {}").cancel(std::future::ready(()))).await?;
assert_eq!(first.status, sandbox::Outcome::Cancelled);
let next = sandbox.js.exec("text(1)").await?;
assert_eq!(next.status, sandbox::Outcome::Exited(0));
```

The first request reports `cancelled` or propagates Zig’s `error.Canceled`. The second reports `exited`.

> **Session turns**
>
> Unlike a fresh run, a cancelled `session.exec` rejects with the abort reason. Restore a checkpoint before continuing an interrupted turn.
