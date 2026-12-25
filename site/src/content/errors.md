# Results

Every run returns one result: a status and the output emitted before the run stopped.

```mermaid
flowchart LR
  run["Run"] -->|"finished"| ok["ok"]
  run -->|"threw"| failed["failed"]
  run -->|"tool outside grants"| denied["denied"]
  run -->|"ceiling reached"| limited["limited"]
  run -->|"host stops it"| cancelled["cancelled"]
```

Fresh runs, session turns and nested `js.exec` calls all return a result. `failed` carries `error.message`, `denied` names the call in `tool`, and `limited` names the ceiling in `limit`. A session turn that stops early still reports the values it stored.

A request that cannot start throws a host error instead of returning a result. [Codes](#codes) lists every status detail and error code.

**Example: read partial output after a failure.** The script reports its progress, then throws on an item with no price.

```ts
// Run a script that reports progress, then throws.
import { Runtime } from 'zembed'

await using runtime = await Runtime.create()

const result = await runtime.js.exec(`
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

try std.testing.expectError(error.Failed, runtime.js.exec(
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
let failure = runtime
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
  _ = try await runtime.js.exec(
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
> A guest never sees the original exception from a host handler. It receives `Tool failed` instead, so the host logs the cause.
