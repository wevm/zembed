# Cancellation

Cancellation stops one run from outside while other runs on the sandbox continue. It bounds time, which [fuel](#limits) does not measure.

TypeScript takes an `AbortSignal` in the run's options, and `AbortSignal.timeout(ms)` sets a deadline. Zig cancels the `Io` task that runs the request. Rust takes any future in `Exec::cancel` and cancels the run when it completes. Swift cancels the run when the task that awaits it is cancelled.

A cancelled run reports `cancelled`, or `error.Canceled` in Zig. Cancellation cannot undo a write that already happened. To stop every run at once, close the owner or [revoke a view](#scopes).

**Example: stop a stuck script and run the next one.** The first script never ends, so the host cancels it. The next script runs on the same sandbox.

```ts
// Cancel a stuck run, then start the next one.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const stop = new AbortController()

// [!code highlight:4]
const stuck = sandbox.js.exec('while (true) {}', {
  signal: stop.signal,
})
stop.abort()

const next = await sandbox.js.exec("text('ready')")
console.log((await stuck).status, next.output)
// cancelled [{ text: 'ready', type: 'text' }]
```

```zig
// Cancel a stuck run, then start the next one.
var stuck = try init.io.concurrent(sdk.Sandbox.JavaScript.exec, .{
    sandbox.js, "while (true) {}", .{},
});
if (stuck.cancel(init.io)) |finished| { // [!code highlight:4]
    var result = finished;
    result.deinit();
} else |err| if (err != error.Canceled) return err;

var next = try sandbox.js.exec("text('ready')", .{});
defer next.deinit();
std.debug.print("{s}\n", .{next.output[0].text}); // ready
```

```rust
// Cancel a stuck run, then start the next one.
// A ready future cancels the run at its first check.
// [!code highlight:7]
let stuck = sandbox
    .js
    .exec_with(
        "while (true) {}",
        sandbox::Exec::default().cancel(std::future::ready(())),
    )
    .await;

let next = sandbox.js.exec("text('ready')").await?;
assert!(matches!(stuck, Err(zembed::RunError::Cancelled { .. })));
assert_eq!(next.output, [zembed::Output::Text("ready".into())]);
```

```swift
// Cancel a stuck run, then start the next one.
// A cancelled task stops the run at its first check.
// [!code highlight:2]
let stuck = Task { try await sandbox.js.exec("while (true) {}") }
stuck.cancel()

let next = try await sandbox.js.exec("text('ready')")
guard case .failure(RunError.cancelled) = await stuck.result else {
  fatalError("expected a cancelled run")
}
precondition(next.output == [.text("ready")])
```

The stuck run reports `cancelled`, and the next run prints `ready`.

> **Session turns**
>
> A cancelled session turn also reports `cancelled`. Restore a checkpoint before the next turn, as [Sessions](#sessions) explains.
