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
const cell = sandbox.js.spawn(`import * as cell from 'zembed:cell'
  cell.emit('progress', { step: 1 })
  text('done')`)
console.log(cell.state.events)
cell.close()
```

```zig
// The host reads the message beside the output.
var cell = try sandbox.js.spawn(
    \\import * as cell from 'zembed:cell'
    \\cell.emit('progress', { step: 1 })
    \\text('done')
, .{});
defer cell.deinit();
const events = cell.state().events;
try std.testing.expectEqualStrings("progress", events[0].message.name);
try std.testing.expectEqualStrings("{\"step\":1}", events[0].message.data);
try std.testing.expectEqualStrings("done", events[1].output.text);
```

```rust
// The host reads the message beside the output.
let cell = sandbox.js.spawn(
    "import * as cell from 'zembed:cell'
    cell.emit('progress', { step: 1 })
    text('done')",
)?;
let [zembed::Event::Message { name, data }, zembed::Event::Output(text)] =
    cell.state().events.as_slice()
else {
    panic!("expected a message and a text event")
};
assert_eq!((name.as_str(), data), ("progress", &zembed::json!({ "step": 1 })));
assert_eq!(text, &zembed::Output::Text("done".into()));
```

The events hold the `progress` message with `{"step":1}`, then the text `done`.

**Example: listen for messages in a session.** A listener receives each message, and the turn's output keeps only the text.

```ts
// Count progress messages across a session turn.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const session = sandbox.js.session.create()
const steps: unknown[] = []
session.on('message', (event) => steps.push(event.data))
const result = await session.exec(`import * as cell from 'zembed:cell'
  for (let step = 1; step <= 3; step++) cell.emit('progress', step)
  text('done')`)
console.log(steps, result.output)
session.close()
```

```zig
// Count progress messages across a session turn.
const Progress = struct {
    count: u32 = 0,
    fn seen(context: ?*anyopaque, event: sdk.Event) void {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        if (std.mem.eql(u8, event.message.name, "progress")) self.count += 1;
    }
};
var progress: Progress = .{};
var session = try sandbox.js.session.create(.{});
defer session.deinit();
_ = try session.on(.message, &progress, Progress.seen);
var result = try session.exec(
    \\import * as cell from 'zembed:cell'
    \\for (let step = 1; step <= 3; step++) cell.emit('progress', step)
    \\text('done')
, .{});
defer result.deinit();
try std.testing.expectEqual(3, progress.count);
try std.testing.expectEqualStrings("done", result.output[0].text);
```

```rust
// Count progress messages across a session turn.
use std::sync::{Arc, Mutex};
let steps = Arc::new(Mutex::new(Vec::new()));
let mut session = sandbox.js.new_session()?;
let seen = steps.clone();
let _subscription = session.on(zembed::EventKind::Message, move |event| {
    if let zembed::Event::Message { data, .. } = event {
        seen.lock().unwrap().push(data.clone());
    }
});
let result = session
    .exec(
        "import * as cell from 'zembed:cell'
        for (let step = 1; step <= 3; step++) cell.emit('progress', step)
        text('done')",
    )
    .await?;
assert_eq!(*steps.lock().unwrap(), [zembed::json!(1), zembed::json!(2), zembed::json!(3)]);
assert_eq!(result.output, [zembed::Output::Text("done".into())]);
```

The listener records `1`, `2` and `3`, and the output holds only `done`.

> **One way**
>
> A message carries no reply. To ask the host for an answer, call a [custom tool](#custom-tools) instead.
