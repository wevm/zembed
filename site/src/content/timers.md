# Timers

Use a session for timers. A fresh `os.js.exec` denies timer requests. A timer alone does not keep a cell alive. Await a promise that the callback resolves when later statements depend on it.

The session driver schedules callbacks automatically. A manual host schedules each pending timer itself. At the deadline, resolve the pending call with `null`. Cancel the scheduled work if `timer-cleared` arrives first.

**Example: wait for a callback before emitting output.**

```js
// Keep the cell alive until the timer fires.
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

await using os = await Os.create({ programs: [javascript()] })
const session = os.js.session.create()
try {
  const timed = await session.exec({
    source: `
      await new Promise(r => setTimeout(r, 1))
      text('ready')
    `,
  })
  console.log(timed.output)
} finally {
  session.close()
}
```

```zig
// The native driver schedules the callback.
var session = try os.js.session.create(.{});
defer session.deinit();
var result = try session.exec(.{
    .source = "await new Promise(r => setTimeout(r, 1)); text('ready')",
});
defer result.deinit();
std.debug.print("{s}\n", .{result.output[0].text});
```

```rust
// The native driver schedules the callback.
let mut session = os.js.session().create(Default::default())?;
let result = session.exec(zembed::ExecOptions {
    spawn: zembed::TurnOptions {
        source: "await new Promise(r => setTimeout(r, 1)); text('ready')",
        ..Default::default()
    }, ..Default::default()
}).await?;
assert_eq!(result.output, [zembed::Output::Text("ready".into())]);
```

The guest emits `ready` after the timer fires. On bare Rust WebAssembly, drive timers manually because the host lacks a timer thread.

> **Two identifiers**
>
> Inside the guest, pass the handle from `setTimeout` to `clearTimeout`. Outside the guest, use the call ID from the timer event.
