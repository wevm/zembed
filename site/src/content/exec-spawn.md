# Exec and spawn

`exec` runs a script to the end, and `spawn` lets the harness drive the cell and answer calls.

```mermaid
flowchart LR
  missing["Missing tool call"] -->|"exec"| denied["Run stops · denied"]
  missing -->|"spawn"| pending["state.pending"]
  pending -->|"harness resolves"| resumed["Run resumes"]
```

A tool passed to `Runtime.create` is supplied, and so are the defaults `js` and `fs`. A tool without a handler, or one a [view](#scopes) leaves out, is missing.

|The guest calls|`exec`|`spawn` with `for await`|
|---|---|---|
|A supplied tool|Runs it|Runs it inside the loop|
|A missing tool|Stops with `denied`|Yields it in `state.pending`|
|`setTimeout`|Fires it|Fires it, unless `timers` is `manual`|

**Example: stop at a missing tool with `exec`.** The runtime supplies `weather` but not `approve`.

```ts
// Run a script whose second tool the runtime lacks.
import { Runtime } from 'zembed'
import { tool } from 'zembed/tools'

await using runtime = await Runtime.create({
  tools: [
    tool({ name: 'weather', actions: { today: () => 'sunny' } }),
  ],
})

const result = await runtime.js.exec(`
  text(await tools.weather.today())
  text(await tools.approve({ plan: 'picnic' }))`)

// [!code highlight:2]
if (result.status === 'denied')
  console.log(result.tool, result.output)
// approve [{ text: 'sunny', type: 'text' }]
```

```zig
// Run a script whose second tool the runtime lacks.
const Weather = struct {
    fn today(_: ?*anyopaque, _: std.Io, _: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        return .{ .value = "\"sunny\"" };
    }
};
var runtime = try sdk.Runtime.create(init.gpa, init.io, .{
    .tools = &.{sdk.tool(.{
        .name = "weather",
        .actions = &.{.{ .name = "today", .run = Weather.today }},
    })},
});
defer runtime.deinit();
var diag: sdk.Diagnostics = .init(init.gpa);
defer diag.deinit();

// [!code highlight:4]
try std.testing.expectError(error.Denied, runtime.js.exec(
    \\text(await tools.weather.today())
    \\text(await tools.approve({ plan: 'picnic' }))
, .{ .diagnostics = &diag }));
std.debug.print("{s} {s}\n", .{ diag.tool.?, diag.output[0].text });
// approve sunny
```

```rust
// Run a script whose second tool the runtime lacks.
let runtime = Runtime::with_tool(
    runtime::tool("weather")
        .action("today", |_, _: zembed::Value| async {
            Ok(zembed::json!("sunny"))
        }),
)?;

let result = runtime
    .js
    .exec(
        "text(await tools.weather.today())
         text(await tools.approve({ plan: 'picnic' }))",
    )
    .await;

// [!code highlight:9]
assert_eq!(
    result,
    Err(zembed::RunError::Denied {
        tool: "approve".into(),
        output: vec![zembed::Output::Text("sunny".into())],
        stored: Box::default(),
        logs: vec![],
    })
);
```

```swift
// Run a script whose second tool the runtime lacks.
let runtime = try await Runtime.with(
  tool("weather").action("today") { _, _ in "sunny" })

do {
  _ = try await runtime.js.exec(
    """
    text(await tools.weather.today())
    text(await tools.approve({ plan: 'picnic' }))
    """)
} catch let RunError.denied(tool, output, _, _) {
  // [!code highlight:2]
  precondition(tool == "approve")
  precondition(output == [.text("sunny")])
}
```

The run prints `sunny`, then stops with `denied`, names `approve` in `tool` and keeps the output.

**Example: answer the missing tool with `spawn`.** The loop runs `weather` itself and yields only `approve`.

```ts
// Run the same script and answer the call the runtime lacks.
import { Runtime } from 'zembed'
import { tool } from 'zembed/tools'

await using runtime = await Runtime.create({
  tools: [
    tool({ name: 'weather', actions: { today: () => 'sunny' } }),
  ],
})
const cell = runtime.js.spawn(`
  text(await tools.weather.today())
  text(await tools.approve({ plan: 'picnic' }))`)

// [!code highlight:7]
for await (const state of cell) {
  for (const call of state.pending) {
    console.log(call)
    // { id: 2, input: { plan: 'picnic' }, name: 'approve', type: 'tool' }
    cell.resolve({ id: call.id, value: true })
  }
}
console.log(cell.result?.output)
// [{ text: 'sunny', type: 'text' }, { text: 'true', type: 'text' }]
```

```zig
// Run the same script and answer the call the runtime lacks.
var cell = try runtime.js.spawn(
    \\text(await tools.weather.today())
    \\text(await tools.approve({ plan: 'picnic' }))
, .{});
defer cell.deinit();

// [!code highlight:7]
while (try cell.next()) |state| {
    for (state.pending) |call| {
        std.debug.print("{s} {s}\n", .{ call.tool, call.input });
        // approve {"plan":"picnic"}
        try cell.resolve(.{ .id = call.id, .value = "true" });
    }
}
var run = try cell.result(null);
defer run.deinit();
std.debug.print("{s} {s}\n", .{ run.output[0].text, run.output[1].text });
// sunny true
```

```rust
// Run the same script and answer the call the runtime lacks.
let mut cell = runtime.js.spawn(
    "text(await tools.weather.today())
     text(await tools.approve({ plan: 'picnic' }))",
)?;

// [!code highlight:7]
while let Some(state) = cell.next().await? {
    let ids: Vec<u32> =
        state.pending.iter().map(|call| call.id()).collect();
    for id in ids {
        cell.resolve(id, true)?;
    }
}
let run = cell.result().ok_or("no result")??;
// [Text("sunny"), Text("true")]
```

```swift
// Run the same script and answer the call the runtime lacks.
let cell = try runtime.js.spawn(
  """
  text(await tools.weather.today())
  text(await tools.approve({ plan: 'picnic' }))
  """)

// [!code highlight:5]
while let state = try await cell.next() {
  for call in state.pending {
    try cell.resolve(call.id, true)
  }
}
let run = try cell.result()!.get()
precondition(run.output == [.text("sunny"), .text("true")])
```

The harness answers `true`, and the result holds `sunny`, then `true`.

**Scripts in other languages continue.** Under `exec`, Python raises an error the source can catch, and the shell returns status 127. Under `spawn`, both yield the call.

**A session turn rejects a missing tool inside the guest.** The guest can catch the error, and the turn continues.

**Use `exec` when the runtime owns every tool.** Use `spawn` when the harness keeps its own checks, sends commands to a [hand](#hands) or needs a [snapshot](#snapshots).

> **Manual cells**
>
> [Manual cells](#manual) covers the loop in full: answering calls by hand, rejecting them and owning timers. [Replay](#replay) covers replaying a cell.
