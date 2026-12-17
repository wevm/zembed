# Session events

A harness can observe the effects of every `session.exec` turn without passing a handler to each turn. Listeners suit logging, metrics and progress displays.

`session.on(type, listener)` registers a listener for one event type, or for `'event'` to receive every effect. It returns an unsubscribe function. `addEventListener` is an alias for `on`, and `off` and `removeEventListener` remove a matching type and function.

Zig registers with `session.on(kind, context, notify)` and removes by ID with `session.off`. Rust returns a `Subscription` guard that unsubscribes when dropped. Swift returns a `Subscription` that unsubscribes when released.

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

**Example: log one turn's tool calls, then unsubscribe.** Two turns quote the same price, and only the first runs while the listener is attached.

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

The listener logs `tool market.price` once. The second turn quotes the price unobserved.

> **Rust captures**
>
> A Rust session listener owns its captures (`Send + 'static`). Pass `ExecOptions::on_event` to one turn to borrow local data instead.
