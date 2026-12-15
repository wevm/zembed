# Results and errors

Every run returns one result, whether it is a fresh run, a session turn or a guest's nested `js.exec`. The result keeps the output emitted before the stop, so a script that prints and then throws still returns its text.

|Status|Meaning|
|---|---|
|`ok`|The guest finished.|
|`failed`|The guest threw or had a syntax error. Read `error.message` and, when present, `error.stack`.|
|`denied`|The guest called a tool outside its grants. `tool` names the call, such as `fs.readText`.|
|`limited`|The run reached a ceiling. `limit` names `fuel`, `memoryBytes`, `operations` or `outputBytes`.|
|`cancelled`|The host cancelled the run, revoked its view or closed the owner.|

TypeScript returns the status as a field. Rust returns `Ok(Run)` or a `RunError` variant: `Failed`, `Denied`, `Limited`, `Cancelled` or `Host`. Zig returns a `Run` or `error.Failed`, `error.Denied`, `error.Limited` or `error.Canceled`, with the details in an optional `Diagnostics`.

A session turn that stops early still reports the values it stored, since the next turn reads them. TypeScript returns them in `stored`, Rust in `RunError::stored()` and Zig in `Diagnostics.stored`.

A request that cannot start throws instead of returning a result. TypeScript throws `Sandbox.HostError`, Rust returns `HostError` and Zig returns an admission error. The code names the cause.

|Host error code|What to check|
|---|---|
|`closed`|The owner closed or the view was revoked.|
|`denied`|A scope asked for a tool, path, variable or host its parent lacks.|
|`limit`|A ceiling is out of range, or all 256 action slots are busy.|
|`unsupported`|An option is malformed, or the build lacks a requested library.|

Manual cells and sessions throw `Errors.HostError` for misuse of their own protocol. [`Image.build`](#images), `Image.validate` and `Sandbox.create` with an image throw it for image errors.

|Cell error code|What to check|
|---|---|
|`closed`|The application used a cell after closing it.|
|`busy`|A session turn is still active.|
|`session-unavailable`|The session failed to start. Restore the last usable checkpoint.|
|`not-paused`|`proceed` only follows a pause.|
|`unknown-call`|The ID is not pending. A settled or cleared call takes no answer.|
|`invalid-snapshot`|The bytes, image, heap ceiling or phase do not match.|
|`invalid-image`|The image came from another engine build or library, or its bytes are damaged.|
|`image-setup`|A setup script failed. The message starts with the setup error's name.|
|`invalid-policy`|The library selection, grants or inherited limits are invalid.|
|`invalid-limit`|A numeric limit is out of range.|
|`unsupported-language`|The runtime lacks the TypeScript parser.|
|`invalid-json`|A value at the host boundary is not JSON.|
|`out-of-memory`|Live data exceeds the heap.|
|`report-limit`|The cell emitted too much between two stops.|
|`timer-limit`|A timer delay or the number of timers is out of range.|
|`invalid-report`|The bridge and wasm module versions differ.|

If a run reports `The cell waits without a pending call.`, a promise has nothing left to settle it. Check that a tool, timer or queued job can resolve it.

**Example: read partial output after a failure.** The script prints `before`, then throws.

```ts
// Run a script that prints, then throws.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const source = `text('before'); throw Error('bad input')`

const result = await sandbox.js.exec(source)

// [!code highlight:2]
if (result.status === 'failed')
  console.log(result.output, result.error.message)
```

```zig
// Run a script that prints, then throws.
// The diagnostics own the message and output until deinit.
var diag: sdk.Diagnostics = .init(init.gpa);
defer diag.deinit();
const source = "text('before'); throw Error('bad input')";

const run = sandbox.js.exec(source, .{ .diagnostics = &diag });
try std.testing.expectError(error.Failed, run);

const expect = std.testing.expectEqualStrings;
// [!code highlight:2]
try expect("Error: bad input", diag.failure.?.message);
try expect("before", diag.output[0].text);
```

```rust
// Run a script that prints, then throws.
let source = "text('before'); throw Error('bad input')";

let failure = sandbox.js.exec(source).await.unwrap_err();

let zembed::RunError::Failed { error, .. } = &failure else {
    panic!("{failure}")
};
let before = [zembed::Output::Text("before".into())];
// [!code highlight:2]
assert_eq!(error.message, "Error: bad input");
assert_eq!(failure.output(), before);
```

The output holds `before`, and the message is `Error: bad input`.

> **Diagnostics**
>
> A guest never sees the original exception from a host handler. It receives `Tool failed` instead, so the host logs the cause.
