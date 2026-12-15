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

await using sandbox = await Sandbox.create({
  tools: [tool({ name: 'market', actions: { price: () => 21 } })],
})
const session = sandbox.js.session.create()
try {
  const unsubscribe = session.on('tool', (event) => console.log(event.type, event.name))
  const first = await session.exec('text(await sandbox.market.price() * 2)')
  unsubscribe()
  const second = await session.exec('text(await sandbox.market.price())')
  console.log(first.output, second.output)
} finally {
  session.close()
}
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
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .tools = &.{sdk.tool(.{
        .name = "market",
        .actions = &.{.{ .name = "price", .run = Host.price }},
    })},
});
defer sandbox.deinit();
var session = try sandbox.js.session.create(.{});
defer session.deinit();
const id = try session.on(.tool, null, Host.log);
var first = try session.exec("text(await sandbox.market.price() * 2)", .{});
defer first.deinit();
session.off(id);
var second = try session.exec("text(await sandbox.market.price())", .{});
defer second.deinit();
std.debug.print("{s} {s}\n", .{ first.output[0].text, second.output[0].text });
```

```rust
// Log each tool call of one turn, then stop listening.
use std::io::Write;
let sandbox = Sandbox::with_tool(
    sandbox::tool("market").action("price", |_, _| async { Ok(zembed::json!(21)) }),
)?;
let mut session = sandbox.js.new_session()?;
let subscription = session.on(zembed::EventKind::Tool, |event| {
    if let zembed::Event::Call(zembed::Call::Tool { tool, .. }) = event {
        let _ = writeln!(std::io::stdout(), "tool {tool}");
    }
});
let first = session.exec("text(await sandbox.market.price() * 2)").await?;
drop(subscription);
let second = session.exec("text(await sandbox.market.price())").await?;
assert_eq!(first.output, [zembed::Output::Text("42".into())]);
assert_eq!(second.output, [zembed::Output::Text("21".into())]);
```

The listener logs `tool market.price` once, for the first turn. The turns emit `42` and `21`.

> **Rust captures**
>
> A Rust session listener owns its captures (`Send + 'static`). Pass `ExecOptions::on_event` to one turn to borrow local data instead.
