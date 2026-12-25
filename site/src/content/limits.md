# Limits and cancellation

Limits stop a run that works too hard. Cancellation stops a run that takes too long.

```mermaid
flowchart LR
  run["Run"] -->|"fuel runs out"| fuel["limited · fuel"]
  run -->|"heap fills"| heap["limited · memoryBytes"]
  run -->|"host cancels"| cancelled["cancelled"]
```

|Limit|Counts|Default|Ceiling|
|---|---|---|---|
|`fuel`|Interpreter work|100 million units|10 billion units|
|`memoryBytes`|The guest heap|64 MiB|64 MiB|

Set limits on the runtime, lower them on a [view](#scopes), then lower them again for one run. Fuel counts work, not time, so a slow tool costs nothing.

**Example: stop a busy wait.** The loop never awaits. One run caps its fuel at 100,000 units.

```ts
// Cap one run's fuel and stop a loop that never awaits.
import { Runtime } from 'zembed'

await using runtime = await Runtime.create()

// [!code highlight:7]
const result = await runtime.js.exec(
  `
  let ready = false
  while (!ready) {}
`,
  { limits: { fuel: 100_000 } },
)

if (result.status === 'limited') console.log(result.limit) // fuel
```

```zig
// Cap one run's fuel and stop a loop that never awaits.
var diag: sdk.Diagnostics = .init(init.gpa);
defer diag.deinit();

try std.testing.expectError(error.Limited, runtime.js.exec(
    \\let ready = false
    \\while (!ready) {}
, .{
    .limits = .{ .fuel = 100_000 }, // [!code highlight]
    .diagnostics = &diag,
}));
std.debug.print("{s}\n", .{@tagName(diag.limit.?)}); // fuel
```

```rust
// Cap one run's fuel and stop a loop that never awaits.
// [!code highlight:10]
let result = runtime
    .js
    .exec_with(
        "
    let ready = false
    while (!ready) {}
",
        runtime::Exec::default().fuel(100_000),
    )
    .await;

assert_eq!(result.unwrap_err().to_string(), "run limited: fuel");
```

```swift
// Cap one run's fuel and stop a loop that never awaits.
do {
  // [!code highlight:6]
  _ = try await runtime.js.exec(
    """
    let ready = false
    while (!ready) {}
    """,
    Exec(fuel: 100_000))
} catch let RunError.limited(limit, _, _, _) {
  print(limit) // fuel
}
```

The run stops and reports `fuel`.

**Nested scripts borrow fuel.** `tools.sh.exec` and `tools.py.exec` borrow half of what the run holds and return the rest.

**Example: stop a hung build.** The build never ends. The lint after it still runs.

```ts
// Stop a hung build script at the fuel of its cell.
import { Runtime } from 'zembed'
import { javascript, sh } from 'zembed/tools'

await using runtime = await Runtime.create({
  tools: [javascript(), sh()],
})

// [!code highlight:8]
const result = await runtime.js.exec(
  `
  const build = await tools.sh.exec('while :; do :; done').catch(e => e.message)
  const lint = await tools.sh.exec('echo clean')
  text(build + ' ' + lint.stdout)
`,
  { limits: { fuel: 2_000_000 } },
)
console.log(result.output) // [{ type: 'text', text: 'Limit clean\n' }]
```

```zig
// Stop a hung build script at the fuel of its cell.
// [!code highlight:5]
var result = try runtime.js.exec(
    \\const build = await tools.sh.exec('while :; do :; done').catch(e => e.message)
    \\const lint = await tools.sh.exec('echo clean')
    \\text(build + ' ' + lint.stdout)
, .{ .limits = .{ .fuel = 2_000_000 } });
defer result.deinit();
std.debug.print("{s}", .{result.output[0].text}); // Limit clean
```

```rust
// Stop a hung build script at the fuel of its cell.
// [!code highlight:10]
let result = runtime
    .js
    .exec_with(
        "
    const build = await tools.sh.exec('while :; do :; done').catch(e => e.message)
    const lint = await tools.sh.exec('echo clean')
    text(build + ' ' + lint.stdout)
",
        runtime::Exec::default().fuel(2_000_000),
    )
    .await?;
let Some(Output::Text(text)) = result.output.first() else {
    return Err("expected text".into());
};

assert_eq!(text, "Limit clean\n");
```

```swift
// Stop a hung build script at the fuel of its cell.
// [!code highlight:7]
let result = try await runtime.js.exec(
  """
  const build = await tools.sh.exec('while :; do :; done').catch(e => e.message)
  const lint = await tools.sh.exec('echo clean')
  text(build + ' ' + lint.stdout)
  """,
  Exec(fuel: 2_000_000))
guard case .text(let text) = result.output.first else { fatalError("expected text") }

print(text, terminator: "") // Limit clean
```

The build fails with `Limit`, and the lint runs on the fuel the cell kept.

**Cancel to bound time.** TypeScript takes an `AbortSignal`. Zig cancels the `Io` task, Rust awaits a future in `Exec::cancel`, and Swift cancels the task. Other runs keep going, and a write that already happened stays.

**Example: stop a stuck script.** The host cancels a loop, then runs the next script.

```ts
// Cancel a stuck run, then start the next one.
import { Runtime } from 'zembed'

await using runtime = await Runtime.create()
const stop = new AbortController()

// [!code highlight:4]
const stuck = runtime.js.exec('while (true) {}', {
  signal: stop.signal,
})
stop.abort()

const next = await runtime.js.exec("text('ready')")
console.log((await stuck).status, next.output)
// cancelled [{ text: 'ready', type: 'text' }]
```

```zig
// Cancel a stuck run, then start the next one.
var stuck = try init.io.concurrent(sdk.Runtime.JavaScript.exec, .{
    runtime.js, "while (true) {}", .{},
});
if (stuck.cancel(init.io)) |finished| { // [!code highlight:4]
    var result = finished;
    result.deinit();
} else |err| if (err != error.Canceled) return err;

var next = try runtime.js.exec("text('ready')", .{});
defer next.deinit();
std.debug.print("{s}\n", .{next.output[0].text}); // ready
```

```rust
// Cancel a stuck run, then start the next one.
// A ready future cancels the run at its first check.
// [!code highlight:7]
let stuck = runtime
    .js
    .exec_with(
        "while (true) {}",
        runtime::Exec::default().cancel(std::future::ready(())),
    )
    .await;

let next = runtime.js.exec("text('ready')").await?;
assert!(matches!(stuck, Err(zembed::RunError::Cancelled { .. })));
assert_eq!(next.output, [zembed::Output::Text("ready".into())]);
```

```swift
// Cancel a stuck run, then start the next one.
// A cancelled task stops the run at its first check.
// [!code highlight:2]
let stuck = Task { try await runtime.js.exec("while (true) {}") }
stuck.cancel()

let next = try await runtime.js.exec("text('ready')")
guard case .failure(RunError.cancelled) = await stuck.result else {
  fatalError("expected a cancelled run")
}
precondition(next.output == [.text("ready")])
```

The stuck run reports `cancelled`, and the next one prints `ready`.

> **Fixed caps**
>
> Every run makes at most 256 action calls, nests 16 levels deep and emits 16 MiB of output. [Limits in detail](#caps) lists every cap.
