# Results and errors

Every run returns one result: a fresh run, a session turn and a guest’s nested `js.exec`. Each result keeps the output emitted before the stop. A guest can emit text and then throw an exception.

|Status|Meaning|
|---|---|
|`ok`|The guest finished.|
|`failed`|Read `error.message` and, when present, `error.stack`.|
|`denied`|The guest called `tool` without a grant.|
|`limited`|Check `limit` for `fuel`, `memoryBytes`, `operations` or `outputBytes`.|
|`cancelled`|The host aborted the request or closed the owner.|

Rust returns `Ok(Run)` or `Err(RunError)`. Zig returns a `Run` or an error, with details in `Diagnostics`.

A session turn that stops early still reports the values it stored, since the next turn reads them. TypeScript returns them in `stored`, Rust in `RunError::stored()` and Zig in `Diagnostics.stored`.

A request that cannot start throws `Sandbox.HostError` instead. Check `code` for a closed owner (`closed`), a forbidden grant (`denied`), invalid ceilings (`limit`) or malformed options (`unsupported`). Cell operations can also throw `Errors.HostError` with these codes.

|Host error code|What to check|
|---|---|
|`closed`|The application used a cell after cleanup.|
|`busy`|Finish the active turn before starting another.|
|`session-unavailable`|Check initialization or restore the last usable checkpoint.|
|`not-paused`|Only call `proceed` after a pause.|
|`unknown-call`|Use a current pending ID. Do not answer a settled or cleared call.|
|`invalid-snapshot`|Check the bytes, image, memory ceiling and phase.|
|`invalid-policy`|Check library selection, grant scopes and inherited limits.|
|`invalid-limit`|Check that the numeric limit fits the accepted range.|
|`unsupported-language`|Select a runtime with the TypeScript parser.|
|`invalid-json`|Check values at the host boundary for JSON compatibility.|
|`out-of-memory`|Reduce live data or increase the permitted heap.|
|`report-limit`|Reduce the amount emitted between stops.|
|`timer-limit`|Check timer delays and outstanding timers.|
|`invalid-report`|Check the bridge and wasm module versions.|

If a run reports `The cell waits without a pending call.`, the promise has no external work left to settle it. Check that a tool, timer or queued job can actually resolve it.

**Example: read partial output after a failure.**

```js
// Inspect a guest exception without losing output.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const failure = await sandbox.js.exec(`text('before'); throw Error('bad input')`)
if (failure.status === 'failed')
  console.log(failure.output, failure.error.message)
```

```zig
// The diagnostics own the message and partial output until deinit.
var diag: sdk.Diagnostics = .init(init.gpa);
defer diag.deinit();
const source = "text('before'); throw Error('bad input')";
try std.testing.expectError(error.Failed, sandbox.js.exec(source, .{ .diagnostics = &diag }));
std.debug.assert(std.mem.eql(u8, diag.failure.?.message, "Error: bad input"));
std.debug.assert(std.mem.eql(u8, diag.output[0].text, "before"));
```

```rust
// A guest exception returns its message and the output before it.
let failure = sandbox.js.exec("text('before'); throw Error('bad input')").await.unwrap_err();
let zembed::RunError::Failed { error, .. } = &failure else { panic!("{failure}") };
assert_eq!(error.message, "Error: bad input");
assert_eq!(failure.output(), [zembed::Output::Text("before".into())]);
```

The output still contains `before`. The message is `Error: bad input`.

> **Diagnostics**
>
> Use `error.stack` when present. The guest cannot inspect the original exception thrown inside a host handler. [Host errors](https://github.com/wevm/zembed/tree/f602298/bindings/ts/src/Errors.ts)
