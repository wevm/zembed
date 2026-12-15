# Timers

A harness can let guest code wait with `setTimeout` inside a session. A fresh `sandbox.js.exec` run denies timers and stops with `denied`.

The session driver schedules each callback for `session.exec` and resumes the turn at the deadline. A timer alone does not keep a cell alive. The turn ends once no promise remains pending, so await a promise that the callback settles.

**A host that settles calls by hand schedules timers itself.** A manual cell's [`for await`](#manual) loop fires them instead, unless the cell passes `timers: 'manual'`. A timer arrives in `state.pending` as a call with type `timer`, an `id` and `delayMs`. At the deadline, resolve that call with `null`. If a `timer-cleared` event names the call first, drop the scheduled work.

**Example: back off before a retry.** The guest awaits a promise that the timer settles, which keeps the turn alive for the delay.

```ts
// Back off for 10 ms, then report the retry.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const session = sandbox.js.session.create()

// [!code highlight:4]
const result = await session.exec(`
  await new Promise((resolve) => setTimeout(resolve, 10))
  text('retrying')
`)
console.log(result.output) // [{ text: 'retrying', type: 'text' }]
```

```zig
// Back off for 10 ms, then report the retry.
var session = try sandbox.js.session.create(.{});
defer session.deinit();

// [!code highlight:4]
var result = try session.exec(
    \\await new Promise((resolve) => setTimeout(resolve, 10))
    \\text('retrying')
, .{});
defer result.deinit();

std.debug.print("{s}\n", .{result.output[0].text}); // retrying
```

```rust
// Back off for 10 ms, then report the retry.
let mut session = sandbox.js.new_session()?;

// [!code highlight:8]
let result = session
    .exec(
        "
        await new Promise((resolve) => setTimeout(resolve, 10))
        text('retrying')
        ",
    )
    .await?;

assert_eq!(
    result.output,
    [zembed::Output::Text("retrying".into())]
);
```

The turn emits `retrying` once the 10 ms timer fires.

> **Two identifiers**
>
> Inside the guest, pass the handle from `setTimeout` to `clearTimeout`. Outside the guest, settle the call by the `id` from its timer call.
