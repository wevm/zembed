# Cancellation

Cancellation stops one run from outside while other runs on the sandbox continue. It bounds time, which [fuel](#limits) does not measure.

TypeScript takes an `AbortSignal` in the run's options, and `AbortSignal.timeout(ms)` sets a deadline. Zig cancels the `Io` task that runs the request. Rust takes any future in `Exec::cancel` and cancels the run when it completes.

A cancelled run reports `cancelled`, or `error.Canceled` in Zig. Cancellation cannot undo a write that already happened. To stop every run at once, close the owner or [revoke a view](#scopes).

**Example: cancel one run and reuse the sandbox.** The first run loops forever until the host cancels it. The second run starts normally.

```ts
// Stop one computation, then run another on the same sandbox.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const stop = new AbortController()
const run = sandbox.js.exec('for (;;) {}', { signal: stop.signal })
stop.abort()
console.log((await run).status)
console.log((await sandbox.js.exec('text(1)')).status)
```

```zig
// Cancel the task instead of closing its owner.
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

The first run reports `cancelled`, and the second reports `ok`.

> **Session turns**
>
> A cancelled session turn also reports `cancelled`. Restore a checkpoint before the next turn, as [Sessions](#sessions) explains.
