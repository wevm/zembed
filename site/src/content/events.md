# Events

Use `session.listen` to observe every `session.exec` turn. The driver notifies listeners synchronously in registration order, then calls the existing `onEvent` or `on_event` hook. A tool still needs a handler that returns its answer.

Each registration is independent. Removal takes effect immediately, and new listeners start with the next event. Session teardown releases listeners. Snapshots omit them. Manual turns expose events through their state instead.

The final `output` array contains only text and images. `stored` contains this turn’s writes.

|Event|Payload|
|---|---|
|text|`text` as a string. Objects and arrays use JSON when possible.|
|image|`dataUrl` and `detail`. Pass a data URL to `image()` in the cell.|
|store|The `key` and its JSON `value`.|
|tool|Call `id`, `name`, `input` and the optional `omitted` flag.|
|timer|Call `id` and `delayMs`.|
|timer-cleared|The cancelled timer’s call `id`.|
|yield|A request for the host to yield control.|

**Example: observe two concurrent calls.**

```js
// Listen to events in the order the cell emits them.
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

await using os = await Os.create({
  programs: [javascript({ tools: { echo: input => input } })],
})
const session = os.js.session.create()
const unsubscribe = session.listen(event => console.log(event.type))
try {
  const pair = await session.exec({
    source: `text(await Promise.all([
      tools.echo(6), tools.echo(14)
    ]))`,
  })
  console.log(pair.output)
} finally {
  unsubscribe()
  session.close()
}
```

```zig
// A session host can observe and answer calls.
const Host = struct {
    fn observe(_: ?*anyopaque, event: sdk.Event) void {
        std.debug.print("{s}\n", .{@tagName(event)});
    }
    fn echo(_: ?*anyopaque, _: std.Io, call: sdk.Call) std.Io.Cancelable!sdk.Answer {
        if (!std.mem.eql(u8, call.tool, "echo")) return .{ .message = "Denied" };
        return .{ .value = call.input };
    }
};
var os = try sdk.Os.create(init.gpa, init.io, .{
    .programs = .{sdk.javascript(.{
        .tools = &.{"echo"}, .tool = Host.echo,
    })},
});
defer os.deinit();
var session = try os.js.session.create(.{});
defer session.deinit();
const id = try session.listen(null, Host.observe);
defer session.unlisten(id);
var pair = try session.exec(.{
    .source = "text(await Promise.all([tools.echo(6), tools.echo(14)]))",
});
defer pair.deinit();
std.debug.print("{s}\n", .{pair.output[0].text});
```

```rust
// Observe a turn through its event handler.
use zembed::{ExecOptions, TurnOptions, Tool};
let echo: Tool<'static> = Box::new(|_, input| Box::pin(async move { Ok(input) }));
let os = Os::create(os::Create {
    programs: [os::javascript([("echo".into(), echo)].into())],
    ..Default::default()
})?;
let mut session = os.js.session().create(Default::default())?;
let pair = session.exec(ExecOptions {
    on_event: Some(Box::new(|event| {
        use std::io::Write;
        let _ = writeln!(std::io::stderr(), "{event:?}");
    })),
    spawn: TurnOptions {
        source: "text(await Promise.all([tools.echo(6), tools.echo(14)]))",
        ..Default::default()
    }, ..Default::default()
}).await?;
assert_eq!(pair.output, [zembed::Output::Text("[6,14]".into())]);
```

The host observes two calls followed by one text item. The handlers can overlap. `Promise.all` preserves input order, so the text contains `[6,14]`.

In Rust, keep the subscription guard across turns. Session listeners own their captures (`Send + 'static`). Use the per-turn hook above to borrow local data instead.

```rust
// Drop the guard to stop observing future events.
use zembed::{ExecOptions, TurnOptions};
let os = Os::create(os::Create::default())?;
let mut session = os.js.session().create(Default::default())?;
let subscription = session.listen(|event| {
    use std::io::Write;
    let _ = writeln!(std::io::stderr(), "{event:?}");
});
session.exec(ExecOptions {
    spawn: TurnOptions { source: "text(42)", ..Default::default() },
    ..Default::default()
}).await?;
drop(subscription);
```

> **Output limits**
>
> The TypeScript driver allows 16 MiB of output per run and 256 pending calls. Each text or image payload counts at least one byte. A report also has a 16 MiB limit.
