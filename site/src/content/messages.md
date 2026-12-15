# Messages

A script can send the host one-way messages while it runs, such as progress updates, without ending the run or waiting for an answer. The guest imports `zembed:cell` and calls `cell.emit(name, data)`.

Each message arrives as a `message` event with its `name` and JSON `data`, in order with the cell's other effects. A [manual cell](#manual) lists it in `state.events`. A [session](#sessions) turn delivers it to [listeners](#session-events).

`js.exec` and `session.exec` deliver it to the run's `onEvent` hook, `on_event` in Zig and Rust. It never joins the run's `output`, but an automatic run charges its name and data to the output budget.

A child that a script starts with `sandbox.js.exec` sends its messages to the same host listeners and hook, in order with the parent's own, at any depth. The guest throws a `TypeError` for an empty name or for data JSON cannot represent. A [snapshot](#snapshots) keeps nothing of a message that already left the cell.

**Example: report progress from a cell.** The message arrives as an event before the text.

```ts
// The host reads the message beside the output.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()

// [!code highlight:5]
const cell = sandbox.js.spawn(`
  import * as cell from 'zembed:cell'
  cell.emit('progress', { step: 1 })
  text('done')
`)
console.log(cell.state.events)
```

```zig
// The host reads the message beside the output.
// [!code highlight:5]
var cell = try sandbox.js.spawn(
    \\import * as cell from 'zembed:cell'
    \\cell.emit('progress', { step: 1 })
    \\text('done')
, .{});
defer cell.deinit();

const events = cell.state().events;
const message = events[0].message;
try std.testing.expectEqualStrings("progress", message.name);
try std.testing.expectEqualStrings("{\"step\":1}", message.data);
try std.testing.expectEqualStrings("done", events[1].output.text);
```

```rust
// The host reads the message beside the output.
use zembed::{Event, Output, json};
// [!code highlight:6]
let source = "
    import * as cell from 'zembed:cell'
    cell.emit('progress', { step: 1 })
    text('done')
";
let cell = sandbox.js.spawn(source)?;

let message = Event::Message {
    name: "progress".into(),
    data: json!({ "step": 1 }),
};
let done = Event::Output(Output::Text("done".into()));
assert_eq!(cell.state().events, [message, done]);
```

The events hold the `progress` message with `{"step":1}`, then the text `done`.

**Example: listen for messages in a session.** A listener receives each message, and the turn's output keeps only the text.

```ts
// Count progress messages across a session turn.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const session = sandbox.js.session.create()
const steps: unknown[] = []

session.on('message', (event) => steps.push(event.data)) // [!code highlight]
const result = await session.exec(`
  import * as cell from 'zembed:cell'
  for (const step of [1, 2, 3]) cell.emit('progress', step)
  text('done')
`)
console.log(steps, result.output)
```

```zig
// Count progress messages across a session turn.
const Progress = struct {
    count: u32 = 0,
    fn seen(context: ?*anyopaque, _: sdk.Event) void {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        self.count += 1;
    }
};
var progress: Progress = .{};
var session = try sandbox.js.session.create(.{});
defer session.deinit();

_ = try session.on(.message, &progress, Progress.seen); // [!code highlight]
var result = try session.exec(
    \\import * as cell from 'zembed:cell'
    \\for (const step of [1, 2, 3]) cell.emit('progress', step)
    \\text('done')
, .{});
defer result.deinit();

try std.testing.expectEqual(3, progress.count);
try std.testing.expectEqualStrings("done", result.output[0].text);
```

```rust
// Count progress messages across a session turn.
use std::sync::{Arc, Mutex};
use zembed::{Event, EventKind, Output, json};
let steps = Arc::new(Mutex::new(Vec::new()));
let seen = steps.clone();
let mut session = sandbox.js.new_session()?;

// [!code highlight:5]
let _subscription = session.on(EventKind::Message, move |event| {
    if let Event::Message { data, .. } = event {
        seen.lock().unwrap().push(data.clone());
    }
});
let source = "
    import * as cell from 'zembed:cell'
    for (const step of [1, 2, 3]) cell.emit('progress', step)
    text('done')
";
let result = session.exec(source).await?;

let expected = [json!(1), json!(2), json!(3)];
assert_eq!(*steps.lock().unwrap(), expected);
assert_eq!(result.output, [Output::Text("done".into())]);
```

The listener records `1`, `2` and `3`, and the output holds only `done`.

> **One way**
>
> A message carries no reply. To ask the host for an answer, call a [custom tool](#custom-tools) instead.
