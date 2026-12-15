# Cancellation

Cancellation stops one run from outside while other runs on the sandbox continue. It bounds time, which [fuel](#limits) does not measure.

TypeScript takes an `AbortSignal` in the run's options, and `AbortSignal.timeout(ms)` sets a deadline. Zig cancels the `Io` task that runs the request. Rust takes any future in `Exec::cancel` and cancels the run when it completes.

A cancelled run reports `cancelled`, or `error.Canceled` in Zig. Cancellation cannot undo a write that already happened. To stop every run at once, close the owner or [revoke a view](#scopes).

**Example: cancel one run and reuse the sandbox.** The first run loops forever until the host cancels it. The second run starts normally.

```ts
// Cancel one run, then start another on the same sandbox.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const stop = new AbortController()

// [!code highlight:2]
const run = sandbox.js.exec('for (;;) {}', { signal: stop.signal })
stop.abort()
console.log((await run).status)

const next = await sandbox.js.exec('text(1)')
console.log(next.status)
```

```zig
// Cancel one run, then start another on the same sandbox.
var run = try init.io.concurrent(sdk.Sandbox.JavaScript.exec, .{
    sandbox.js, "for (;;) {}", .{},
});

if (run.cancel(init.io)) |finished| { // [!code highlight]
    var result = finished;
    result.deinit();
} else |err| if (err != error.Canceled) return err;

var next = try sandbox.js.exec("text(1)", .{});
defer next.deinit();
```

```rust
// Cancel one run, then start another on the same sandbox.
// A ready future cancels the run at its first check.
let ready = std::future::ready(());
let cancel = sandbox::Exec::default().cancel(ready); // [!code highlight]

let first = sandbox.js.exec_with("for (;;) {}", cancel).await;
assert!(matches!(first, Err(zembed::RunError::Cancelled { .. })));

let next = sandbox.js.exec("text(1)").await?;
assert_eq!(next.output, [zembed::Output::Text("1".into())]);
```

The first run reports `cancelled`, and the second reports `ok`.

> **Session turns**
>
> A cancelled session turn also reports `cancelled`. Restore a checkpoint before the next turn, as [Sessions](#sessions) explains.
