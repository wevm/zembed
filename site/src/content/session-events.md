# Session events

A harness can observe the effects of every `session.exec` turn without passing a handler to each turn. Listeners suit logging, metrics and progress displays.

`session.on(type, listener)` registers a listener for one event type, or for `'event'` to receive every effect. It returns an unsubscribe function. `addEventListener` is an alias for `on`, and `off` and `removeEventListener` remove a matching type and function.

Zig registers with `session.on(kind, context, notify)` and removes by ID with `session.off`. Rust returns a `Subscription` guard that unsubscribes when dropped.

Listeners run synchronously in registration order, before the turn's `onEvent` hook and before the driver dispatches a call. They observe and never answer. A tool still needs a handler that returns its result.

A removal takes effect at once, and an addition starts with the next event. Closing the session clears its listeners, and [snapshots](#snapshots) omit them. A [manual turn](#manual) reports its events through `state` instead.

|Event type|Payload|
|---|---|
|`text`|`text` as a string.|
|`image`|`dataUrl` and `detail`.|
|`store`|The `key` and its JSON `value`.|
|`tool`|Call `id`, `name`, `input` and the optional `omitted` flag.|
|`timer`|Call `id` and `delayMs`.|
|`timer-cleared`|The cleared timer's call `id`.|
|`yield`|A request for the host to yield control.|
|`message`|The `name` and JSON `data` from [`cell.emit`](#messages).|

**Example: log tool calls, then unsubscribe.**

```ts
// Log each tool call of one turn, then stop listening.
import { Sandbox } from 'zembed'
import { tool } from 'zembed/tools'

const market = tool({
  name: 'market',
  actions: { price: () => 21 },
})
await using sandbox = await Sandbox.create({ tools: [market] })
const session = sandbox.js.session.create()
const twice = 'text(await sandbox.market.price() * 2)'
const once = 'text(await sandbox.market.price())'

// [!code highlight:1]
const unsubscribe = session.on('tool', (event) => {
  console.log(event.type, event.name)
})
const first = await session.exec(twice)
unsubscribe() // [!code highlight]
const second = await session.exec(once)

console.log(first.output, second.output)
```

```zig
// Log each tool call of one turn, then stop listening.
const Host = struct {
    fn price(_: ?*anyopaque, _: std.Io, _: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        return .{ .value = "21" };
    }

    fn log(_: ?*anyopaque, event: sdk.Event) void {
        std.debug.print("tool {s}\n", .{event.call.tool});
    }
};
const market = sdk.tool(.{
    .name = "market",
    .actions = &.{.{ .name = "price", .run = Host.price }},
});
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .tools = &.{market},
});
defer sandbox.deinit();
var session = try sandbox.js.session.create(.{});
defer session.deinit();
const twice = "text(await sandbox.market.price() * 2)";
const once = "text(await sandbox.market.price())";

const id = try session.on(.tool, null, Host.log); // [!code highlight]
var first = try session.exec(twice, .{});
defer first.deinit();
session.off(id); // [!code highlight]
var second = try session.exec(once, .{});
defer second.deinit();

std.debug.print("{s}\n", .{first.output[0].text});
std.debug.print("{s}\n", .{second.output[0].text});
```

```rust
// Log each tool call of one turn, then stop listening.
use std::io::Write;
use zembed::{Call, Event, EventKind, Output, json};
let market = sandbox::tool("market")
    .action("price", |_, _| async { Ok(json!(21)) });
let sandbox = Sandbox::with_tool(market)?;
let mut session = sandbox.js.new_session()?;
let twice = "text(await sandbox.market.price() * 2)";
let once = "text(await sandbox.market.price())";

// [!code highlight:1]
let subscription = session.on(EventKind::Tool, |event| {
    if let Event::Call(Call::Tool { tool, .. }) = event {
        let _ = writeln!(std::io::stdout(), "tool {tool}");
    }
});
let first = session.exec(twice).await?;
drop(subscription); // [!code highlight]
let second = session.exec(once).await?;

assert_eq!(first.output, [Output::Text("42".into())]);
assert_eq!(second.output, [Output::Text("21".into())]);
```

The listener logs `tool market.price` once, for the first turn. The turns emit `42` and `21`.

> **Rust captures**
>
> A Rust session listener owns its captures (`Send + 'static`). Pass `ExecOptions::on_event` to one turn to borrow local data instead.
