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
const run = sandbox.js.exec('for (;;) {}', { signal: stop.signal })
stop.abort()
console.log((await run).status)
console.log((await sandbox.js.exec('text(1)')).status)
```

```zig
// Cancel the task rather than closing its owner.
var run = try init.io.concurrent(sdk.Sandbox.JavaScript.exec, .{
    sandbox.js, "for (;;) {}", .{},
});
if (run.cancel(init.io)) |finished| {
    var result = finished;
    result.deinit();
} else |err| if (err != error.Canceled) return err;
var next = try sandbox.js.exec("text(1)", .{});
defer next.deinit();
```

```rust
// A ready future cancels only the first run.
let cancel = sandbox::Exec::default().cancel(std::future::ready(()));
let first = sandbox.js.exec_with("for (;;) {}", cancel).await;
assert!(matches!(first, Err(zembed::RunError::Cancelled { .. })));
let next = sandbox.js.exec("text(1)").await?;
assert_eq!(next.output, [zembed::Output::Text("1".into())]);
```

The first request reports `cancelled`, or `error.Canceled` in Zig. The second reports `ok`.

> **Session turns**
>
> A cancelled `session.exec` also reports `cancelled`. Restore a checkpoint before continuing an interrupted turn.
