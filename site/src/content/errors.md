# Receipts and errors

A fresh run returns an `Os.Result` receipt. Check `status` before using the output. A guest can emit text and then throw an exception.

|Status|Meaning|
|---|---|
|`exited`|The module finished with code `0`.|
|`failed`|Check `reason` for `guest` or `permission-denied`.|
|`limited`|Check `limit` for `fuel`, `memoryBytes`, `operations` or `outputBytes`.|
|`cancelled`|The host aborted the request or closed the owner.|

A request that cannot start throws `Os.HostError` instead. Check `code` for a closed owner (`closed`), a forbidden grant (`denied`), invalid ceilings (`limit`) or malformed options (`unsupported`).

Session turns return `done` or `failed`. A failed turn includes `error.message` and sometimes `error.stack`. Cell operations can also throw `Errors.HostError` with these codes.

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
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

await using os = await Os.create({ programs: [javascript()] })
const failure = await os.js.exec({
  source: `text('before'); throw Error('bad input')`,
})
if (failure.status === 'failed')
  console.log(failure.output, failure.reason)
```

```zig
// The receipt owns partial output until deinit.
var failure = try os.js.exec(.{
    .source = "text('before'); throw Error('bad input')",
});
defer failure.deinit();
std.debug.assert(failure.status.failed == .guest);
std.debug.assert(std.mem.eql(u8, failure.output[0].text, "before"));
```

```rust
// A guest exception still produces a receipt.
let failure = os.js.exec(os::Exec {
    source: "text('before'); throw Error('bad input')",
    ..Default::default()
}).await?;
assert_eq!(failure.status, os::Outcome::Failed(os::Reason::Guest));
assert_eq!(failure.output, [zembed::Output::Text("before".into())]);
```

The output still contains `before`. The reason is `guest`.

> **Diagnostics**
>
> Use `error.stack` when present. The guest cannot inspect the original exception thrown inside a host handler. [Host errors](https://github.com/wevm/zembed/tree/f602298/bindings/ts/src/Errors.ts)
