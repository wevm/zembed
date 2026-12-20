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

Swift returns a `Run` or throws a `RunError` case: `.failed`, `.denied`, `.limited`, `.cancelled` or `.host`.

A session turn that stops early still reports the values it stored, since the next turn reads them. TypeScript returns them in `stored`, Rust in `RunError::stored()`, Swift in the `stored` of `.failed`, `.denied` and `.limited` and Zig in `Diagnostics.stored`.

A request that cannot start throws instead of returning a result. TypeScript throws `Sandbox.HostError`, Rust returns `HostError`, Swift throws `HostError`, such as `HostError.closed`, and Zig returns an admission error. The code names the cause.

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
|`invalid-snapshot`|The bytes are damaged, or the heap ceiling or phase does not match.|
|`stale-snapshot`|The workspace, grants or image changed since the checkpoint, or another build wrote a session snapshot.|
|`incompatible`|Another release wrote the checkpoint. `reason` names its `format`, `spec-version` or `fingerprint`. See [recovery](#recovery).|
|`diverged`|A replay met a call or a clock read that its answers do not match, or the run ended first.|
|`invalid-image`|The image came from another engine build or library, or its bytes are damaged.|
|`image-setup`|A setup script failed. The message starts with the setup error's name.|
|`invalid-policy`|The library selection, grants or inherited limits are invalid.|
|`invalid-limit`|A numeric limit is out of range.|
|`unsupported-language`|The runtime lacks the TypeScript parser.|
|`invalid-json`|A value at the host boundary is not JSON.|
|`out-of-memory`|Live data exceeds the heap.|
|`report-limit`|A manual cell emitted too much between two stops. An automatic run returns `limited` with `outputBytes` instead.|
|`timer-limit`|A timer delay or the number of timers is out of range.|
|`invalid-report`|The bridge and wasm module versions differ.|

If a run reports `The cell waits without a pending call.`, a promise has nothing left to settle it. Check that a tool, timer or queued job can resolve it. A cell with manual timers or a restored cell keeps waiting instead.

**Example: read partial output after a failure.** The script reports its progress, then throws on an item with no price. The output before the throw survives.

```ts
// Run a script that reports progress, then throws.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()

const result = await sandbox.js.exec(`
  text('Checked 2 of 3 items')
  throw Error('No price for lamp')
`)

// [!code highlight:2]
if (result.status === 'failed')
  console.log(result.output, result.error.message)
// [{ text: 'Checked 2 of 3 items', type: 'text' }] Error: No price for lamp
```

```zig
// Run a script that reports progress, then throws.
// The diagnostics own the message and output until deinit.
var diag: sdk.Diagnostics = .init(init.gpa);
defer diag.deinit();

try std.testing.expectError(error.Failed, sandbox.js.exec(
    \\text('Checked 2 of 3 items')
    \\throw Error('No price for lamp')
, .{ .diagnostics = &diag }));

// [!code highlight:4]
std.debug.print("{s}\n{s}\n", .{
    diag.output[0].text,
    diag.failure.?.message,
});
// Checked 2 of 3 items
// Error: No price for lamp
```

```rust
// Run a script that reports progress, then throws.
let failure = sandbox
    .js
    .exec(
        "
    text('Checked 2 of 3 items')
    throw Error('No price for lamp')
",
    )
    .await
    .unwrap_err();

// [!code highlight:9]
assert_eq!(
    failure.output(),
    [zembed::Output::Text("Checked 2 of 3 items".into())]
);
assert_eq!(
    failure.to_string(),
    "run failed: Error: No price for lamp"
);
```

```swift
// Run a script that reports progress, then throws.
do {
  _ = try await sandbox.js.exec(
    """
    text('Checked 2 of 3 items')
    throw Error('No price for lamp')
    """)
} catch let RunError.failed(error, output, _, _) {
  // [!code highlight:2]
  precondition(output == [.text("Checked 2 of 3 items")])
  precondition(error.message == "Error: No price for lamp")
}
```

The output holds `Checked 2 of 3 items`, and the message is `Error: No price for lamp`.

> **Diagnostics**
>
> A guest never sees the original exception from a host handler. It receives `Tool failed` instead, so the host logs the cause. A failed file call reads its Node code, such as `ENOENT` or `EXDEV`, which the error also carries as `code`. Malformed file input reads `Tool failed`, and a refusal reads `Denied` in Zig and Rust. A nested script or a file read past its view's memory reads `Limit`.
