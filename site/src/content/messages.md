# Messages and events

A guest sends the host one-way messages with `cell.emit`, and session listeners observe every effect of a turn.

```mermaid
sequenceDiagram
  participant Guest
  participant Host as Host listener
  Guest->>Host: cell.emit progress 25
  Note over Guest: run continues
  Guest->>Host: cell.emit progress 50
  Note over Guest: text done, run ends
```

Each message arrives as a `message` event with its `name` and JSON `data`, in order with the cell's other effects. It never joins the output. A child from `tools.js.exec` sends its messages to the same host.

**Example: report progress from a cell.** The guest imports `zembed:cell` and emits before its text.

```ts
// The host reads the message beside the output.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()

// [!code highlight:5]
const cell = sandbox.js.spawn(`
  import * as cell from 'zembed:cell'
  cell.emit('progress', { percent: 50 })
  text('done')
`)
console.log(cell.state.events)
// [{ data: { percent: 50 }, name: 'progress', type: 'message' },
//   { text: 'done', type: 'text' }]
```

```zig
// The host reads the message beside the output.
// [!code highlight:5]
var cell = try sandbox.js.spawn(
    \\import * as cell from 'zembed:cell'
    \\cell.emit('progress', { percent: 50 })
    \\text('done')
, .{});
defer cell.deinit();

const events = cell.state().events;
const message = events[0].message;
std.debug.print("{s} {s} {s}\n", .{
    message.name,
    message.data,
    events[1].output.text,
});
// progress {"percent":50} done
```

```rust
// The host reads the message beside the output.
use zembed::{Event, Output, json};
// [!code highlight:7]
let cell = sandbox.js.spawn(
    "
    import * as cell from 'zembed:cell'
    cell.emit('progress', { percent: 50 })
    text('done')
    ",
)?;

assert_eq!(
    cell.state().events,
    [
        Event::Message {
            name: "progress".into(),
            data: json!({ "percent": 50 }),
        },
        Event::Output(Output::Text("done".into())),
    ]
);
```

```swift
// The host reads the message beside the output.
// [!code highlight:6]
let cell = try sandbox.js.spawn(
  """
  import * as cell from 'zembed:cell'
  cell.emit('progress', { percent: 50 })
  text('done')
  """)

precondition(
  cell.state.events == [
    .message(name: "progress", data: ["percent": 50]),
    .output(.text("done")),
  ])
```

The events hold the `progress` message with `{"percent":50}`, then the text `done`.

**Listeners observe and never answer.** `session.on` registers one for an event type, such as `message`, `text`, `tool` or `timer`, or `event` for all. Listeners run in registration order before the driver dispatches a call.

**Example: listen for progress in a session.** A listener receives each message of the turn.

```ts
// Record progress messages across a session turn.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const session = sandbox.js.session.create()
const percents: unknown[] = []

session.on('message', (event) => percents.push(event.data)) // [!code highlight]
const result = await session.exec(`
  import * as cell from 'zembed:cell'
  for (const percent of [25, 50, 100])
    cell.emit('progress', percent)
  text('done')
`)
console.log(percents, result.output)
// [25, 50, 100] [{ text: 'done', type: 'text' }]
```

```zig
// Record progress messages across a session turn.
const Progress = struct {
    percents: [3]u8 = undefined,
    count: usize = 0,

    fn seen(context: ?*anyopaque, event: sdk.Event) void {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        const data = event.message.data;
        self.percents[self.count] = std.fmt.parseInt(u8, data, 10) catch 0;
        self.count += 1;
    }
};
var progress: Progress = .{};
var session = try sandbox.js.session.create(.{});
defer session.deinit();

_ = try session.on(.message, &progress, Progress.seen); // [!code highlight]
var result = try session.exec(
    \\import * as cell from 'zembed:cell'
    \\for (const percent of [25, 50, 100])
    \\  cell.emit('progress', percent)
    \\text('done')
, .{});
defer result.deinit();

const percents = progress.percents[0..progress.count];
std.debug.print("{any} {s}\n", .{ percents, result.output[0].text });
// { 25, 50, 100 } done
```

```rust
// Record progress messages across a session turn.
use std::sync::{Arc, Mutex};
use zembed::{Event, EventKind, Output, json};
let percents = Arc::new(Mutex::new(Vec::new()));
let seen = percents.clone();
let mut session = sandbox.js.new_session()?;

// [!code highlight:5]
let _subscription = session.on(EventKind::Message, move |event| {
    if let Event::Message { data, .. } = event {
        seen.lock().unwrap().push(data.clone());
    }
});
let result = session
    .exec(
        "
        import * as cell from 'zembed:cell'
        for (const percent of [25, 50, 100])
          cell.emit('progress', percent)
        text('done')
        ",
    )
    .await?;

assert_eq!(
    *percents.lock().unwrap(),
    [json!(25), json!(50), json!(100)]
);
assert_eq!(result.output, [Output::Text("done".into())]);
```

```swift
// Record progress messages across a session turn.
let session = try sandbox.js.session.create()

// [!code highlight:5]
let subscription = session.on(.message) { event in
  if case .message(_, let data) = event {
    print(data) // 25, then 50, then 100
  }
}
let result = try await session.exec(
  """
  import * as cell from 'zembed:cell'
  for (const percent of [25, 50, 100])
    cell.emit('progress', percent)
  text('done')
  """)

precondition(result.output == [.text("done")])
```

The listener records `25`, `50` and `100`, and the output holds only `done`.

**Example: log one turn's tool calls, then unsubscribe.** Two turns quote a price, and the listener sees only the first.

```ts
// Log the tool calls of one turn, then stop listening.
import { Sandbox } from 'zembed'
import { tool } from 'zembed/tools'

await using sandbox = await Sandbox.create({
  tools: [tool({ name: 'market', actions: { price: () => 21 } })],
})
const session = sandbox.js.session.create()
const quote = 'text(await tools.market.price())'

// [!code highlight:3]
const unsubscribe = session.on('tool', (event) => {
  console.log(event.type, event.name) // tool market.price
})
await session.exec(quote)
unsubscribe() // [!code highlight]
await session.exec(quote)
```

```zig
// Log the tool calls of one turn, then stop listening.
const Host = struct {
    fn price(
        _: ?*anyopaque,
        _: std.Io,
        _: sdk.Invocation,
    ) std.Io.Cancelable!sdk.Answer {
        return .{ .value = "21" };
    }

    fn log(_: ?*anyopaque, event: sdk.Event) void {
        std.debug.print("tool {s}\n", .{event.call.tool});
        // tool market.price
    }
};
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .tools = &.{sdk.tool(.{
        .name = "market",
        .actions = &.{.{ .name = "price", .run = Host.price }},
    })},
});
defer sandbox.deinit();
var session = try sandbox.js.session.create(.{});
defer session.deinit();
const quote = "text(await tools.market.price())";

const id = try session.on(.tool, null, Host.log); // [!code highlight]
var first = try session.exec(quote, .{});
defer first.deinit();
session.off(id); // [!code highlight]
var second = try session.exec(quote, .{});
defer second.deinit();
```

```rust
// Log the tool calls of one turn, then stop listening.
use zembed::{Call, Event, EventKind, json};
let sandbox = Sandbox::with_tool(
    sandbox::tool("market")
        .action("price", |_, _: zembed::Value| async {
            Ok(json!(21))
        }),
)?;
let mut session = sandbox.js.new_session()?;
let quote = "text(await tools.market.price())";

// [!code highlight:5]
let subscription = session.on(EventKind::Tool, |event| {
    if let Event::Call(Call::Tool { tool, .. }) = event {
        println!("tool {tool}"); // tool market.price
    }
});
session.exec(quote).await?;
drop(subscription); // [!code highlight]
session.exec(quote).await?;
```

```swift
// Log the tool calls of one turn, then stop listening.
let sandbox = try await Sandbox.with(
  tool("market").action("price") { _, _ in 21 })
let session = try sandbox.js.session.create()
let quote = "text(await tools.market.price())"

// [!code highlight:5]
var subscription: Subscription? = session.on(.tool) { event in
  if case .call(.tool(_, let name, _, _)) = event {
    print("tool \(name)") // tool market.price
  }
}
_ = try await session.exec(quote)
subscription = nil // [!code highlight]
_ = try await session.exec(quote)
```

The listener logs `tool market.price` once.

> **One way**
>
> A message carries no reply. To ask the host for an answer, call a [custom tool](#custom-tools) instead.
