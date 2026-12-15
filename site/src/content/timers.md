# Timers

A harness can let guest code wait with `setTimeout` inside a session. A fresh `sandbox.js.exec` run denies timers and stops with `denied`.

The session driver schedules each callback for `session.exec` and resumes the turn at the deadline. A timer alone does not keep a cell alive. The turn ends once no promise remains pending, so await a promise that the callback settles.

**Manual hosts schedule timers themselves.** A timer arrives in `state.pending` as a call with type `timer`, an `id` and `delayMs`. At the deadline, resolve that call with `null`. If a `timer-cleared` event names the call first, drop the scheduled work.

**Example: wait for a timeout.**

```ts
// Keep the turn alive until the timer fires.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const session = sandbox.js.session.create()

// [!code highlight:4]
const result = await session.exec(`
  await new Promise((resolve) => setTimeout(resolve, 10))
  text('ready')
`)
console.log(result.output)
```

```zig
// Keep the turn alive until the timer fires.
var session = try sandbox.js.session.create(.{});
defer session.deinit();

// [!code highlight:4]
var result = try session.exec(
    \\await new Promise((resolve) => setTimeout(resolve, 10))
    \\text('ready')
, .{});
defer result.deinit();

std.debug.print("{s}\n", .{result.output[0].text});
```

```rust
// Keep the turn alive until the timer fires.
let mut session = sandbox.js.new_session()?;

// [!code highlight:5]
let source = "
    await new Promise((resolve) => setTimeout(resolve, 10))
    text('ready')
";
let result = session.exec(source).await?;

assert_eq!(result.output, [zembed::Output::Text("ready".into())]);
```

The turn emits `ready` after the timer fires.

> **Two identifiers**
>
> Inside the guest, pass the handle from `setTimeout` to `clearTimeout`. Outside the guest, settle the call by the `id` from its timer call.
