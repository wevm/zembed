# Exec and spawn

Zembed runs a script in two ways. `exec` is automatic: the sandbox runs the script to the end and returns a [result](#errors). `spawn` is manual: the harness drives a live cell and answers the calls the sandbox cannot.

|Question|`exec`|`spawn`|
|---|---|---|
|Who drives the run|The sandbox, to the end|The harness, with `for await`|
|A tool the sandbox supplies|Runs|Runs inside the loop|
|A tool the sandbox lacks|Fails the run with `denied`|Returns to the harness as a pending call|
|Snapshot and replay|No|Yes|

**A tool passed to `Sandbox.create` is supplied.** The sandbox holds its handler, so both modes run it, synchronous or async, and return its value to the guest. The defaults `js` and `fs` count too.

**A tool the guest calls without a handler is missing.** Guest code can call any name under `tools`, such as `tools.approve()`. `exec` has no one to ask, so it stops the run. `spawn` passes the call to the harness and waits for its answer.

**Example: stop at a missing tool with `exec`.** The sandbox supplies `weather` but not `approve`. Watch where the run stops.

```ts
// Run a script whose second tool the sandbox lacks.
import { Sandbox } from 'zembed'
import { tool } from 'zembed/tools'

await using sandbox = await Sandbox.create({
  tools: [
    tool({ name: 'weather', actions: { today: () => 'sunny' } }),
  ],
})

const result = await sandbox.js.exec(`
  text(await tools.weather.today())
  text(await tools.approve({ plan: 'picnic' }))`)

// [!code highlight:2]
if (result.status === 'denied')
  console.log(result.tool, result.output)
// approve [{ text: 'sunny', type: 'text' }]
```

```zig
// Run a script whose second tool the sandbox lacks.
const Weather = struct {
    fn today(_: ?*anyopaque, _: std.Io, _: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        return .{ .value = "\"sunny\"" };
    }
};
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .tools = &.{sdk.tool(.{
        .name = "weather",
        .actions = &.{.{ .name = "today", .run = Weather.today }},
    })},
});
defer sandbox.deinit();
var diag: sdk.Diagnostics = .init(init.gpa);
defer diag.deinit();

// [!code highlight:4]
try std.testing.expectError(error.Denied, sandbox.js.exec(
    \\text(await tools.weather.today())
    \\text(await tools.approve({ plan: 'picnic' }))
, .{ .diagnostics = &diag }));
std.debug.print("{s} {s}\n", .{ diag.tool.?, diag.output[0].text });
// approve sunny
```

```rust
// Run a script whose second tool the sandbox lacks.
let sandbox = Sandbox::with_tool(
    sandbox::tool("weather")
        .action("today", |_, _: zembed::Value| async {
            Ok(zembed::json!("sunny"))
        }),
)?;

let result = sandbox
    .js
    .exec(
        "text(await tools.weather.today())
         text(await tools.approve({ plan: 'picnic' }))",
    )
    .await;

// [!code highlight:8]
assert_eq!(
    result,
    Err(zembed::RunError::Denied {
        tool: "approve".into(),
        output: vec![zembed::Output::Text("sunny".into())],
        stored: zembed::Stored::new(),
    })
);
```

```swift
// Run a script whose second tool the sandbox lacks.
let sandbox = try Sandbox.with(
  tool("weather").action("today") { _, _ in "sunny" })

do {
  _ = try await sandbox.js.exec(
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

The sandbox runs `weather` and prints `sunny`. The run then stops with `denied`, names `approve` in `tool` and keeps the output printed before the stop.

**Example: answer the missing tool with `spawn`.** The same sandbox runs the same script. The loop runs `weather` itself and yields only `approve`.

```ts
// Run the same script and answer the call the sandbox lacks.
import { Sandbox } from 'zembed'
import { tool } from 'zembed/tools'

await using sandbox = await Sandbox.create({
  tools: [
    tool({ name: 'weather', actions: { today: () => 'sunny' } }),
  ],
})
const cell = sandbox.js.spawn(`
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
// Run the same script and answer the call the sandbox lacks.
var cell = try sandbox.js.spawn(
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
// Run the same script and answer the call the sandbox lacks.
let mut cell = sandbox.js.spawn(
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
// Run the same script and answer the call the sandbox lacks.
let cell = try sandbox.js.spawn(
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

The loop yields once, with `approve` and its input. The harness answers `true`, and the result holds `sunny`, then `true`.

**Every call the guest makes takes one of these paths.**

|The guest calls|`exec`|`spawn` with `for await`|
|---|---|---|
|A supplied tool, synchronous or async|Runs it and returns the value|Runs it inside the loop and returns the value|
|A tool the sandbox lacks|Stops with `denied` and names it in `tool`|Yields it in `state.pending` for `resolve` or `reject`|
|`setTimeout`|Fires it at the deadline|Fires it inside the loop, unless `timers` is `manual`|
|A file outside the permissions|Throws an error the guest can catch|Throws an error the guest can catch|

**The loop runs supplied tools, not `resolve`.** A cell driven by hand without `for await` lists supplied calls in `state.pending` too, and the harness answers them itself.

**A view narrows what counts as supplied.** A tool that a [`scope`](#scopes) view or the `tools` option of `exec` leaves out is missing for that run, even when `Sandbox.create` registered it.

**A session turn rejects a missing tool inside the guest.** `session.exec` runs supplied tools and fires [timers](#timers) like `exec`. A missing tool throws an error the guest can catch, and the turn continues.

**Use `exec` when the sandbox owns every tool.** One call returns the result, and a missing tool is a bug the result names. Use `spawn` when the harness keeps its own permission checks, journal or dispatch, or needs a [snapshot](#snapshots) between calls.

> **Manual cells**
>
> [Manual cells](#manual) covers the loop in full: answering calls by hand, rejecting them, owning timers and replaying a cell from its answers.
