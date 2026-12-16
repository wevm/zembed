# Messages

A script can send the host one-way messages while it runs, such as progress updates, without ending the run or waiting for an answer. The guest imports `zembed:cell` and calls `cell.emit(name, data)`.

Each message arrives as a `message` event with its `name` and JSON `data`, in order with the cell's other effects. A [manual cell](#manual) lists it in `state.events`. A [session](#sessions) turn delivers it to [listeners](#session-events).

`js.exec` and `session.exec` deliver it to the run's `onEvent` hook, `on_event` in Zig and Rust. It never joins the run's `output`, but an automatic run charges its name and data to the output budget.

A child that a script starts with `tools.js.exec` sends its messages to the same host listeners and hook, in order with the parent's own, at any depth. The guest throws a `TypeError` for an empty name or for data JSON cannot represent. A [snapshot](#snapshots) keeps nothing of a message that already left the cell.

**Example: report progress from a cell.** The message arrives as an event, in order before the text.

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

**Example: listen for progress in a session.** A listener receives each message, and the turn's output keeps only the text.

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

> **One way**
>
> A message carries no reply. To ask the host for an answer, call a [custom tool](#custom-tools) instead.
