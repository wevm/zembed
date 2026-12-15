# Cell inputs and messages

Attach data and binary input to one cell through options instead of source text, and receive messages without parsing output. The guest imports `zembed:cell` for both. The source stays fixed, so the host never escapes values into code.

`context` holds immutable JSON. The host serializes it apart from the source, up to 1 MiB. The guest reads `cell.context` deeply frozen, or `undefined` when the host passes none. Pass it to `js.exec`, `js.spawn` or `js.session.create`. A session shares one context across its turns.

A snapshot keeps the context. A child that `sandbox.js.exec` starts never sees it, and neither does any other cell.

`bytes` maps names to binary handles. `cell.bytes.take(name)` returns a handle's bytes as a `Uint8Array` once. A second take, an unknown name or a name from another cell throws a `TypeError`. A cell takes at most 256 handles, and their names and bytes together hold at most 8 MiB.

The cell copies the bytes into its own heap and decodes each handle on its take. A snapshot keeps only the untaken handles, so a restore never revives consumed input.

|Input|TypeScript|Zig|Rust|
|---|---|---|---|
|Context|`context: Json`|`.context` as JSON text|`context(Value)` on `Exec`, `SpawnOptions` or `SessionOptions`|
|Oversize context|`invalid-limit`|`error.Limit`|`Error::Limit`|
|Bytes|`bytes: { input }` with `Uint8Array` values|`.bytes` as `[]const sdk.Bytes`|`bytes(name, data)` on the same option types|
|Oversize bytes|`invalid-limit`|`error.Limit`|`Error::Limit`|
|Message event|`{ type: 'message', name, data }`|`Event.message`|`Event::Message`|
|Fresh run hook|`onEvent` on `js.exec`|`Sandbox.Exec.on_event` and `.event_context`|`Exec::on_event`|

`cell.emit(name, data)` sends a one-way message. The name is a non-empty string, and the data is a JSON value or `null` when omitted. A value that JSON cannot represent throws a `TypeError` in the guest. Messages keep their order among outputs, writes and calls.

A message arrives as a [`message` event](#events) in a manual cell's state, a session's listeners or the `onEvent` hook of `js.exec` and `session.exec`. It never enters `Result.output`. In an automatic run, its name and JSON count toward the output budget.

**Example: read context, take bytes and send a message.**

```js
// The source stays fixed. Only the context changes between cells.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const cell = sandbox.js.spawn(
  `import * as cell from 'zembed:cell'
  const data = cell.bytes.take('input')
  cell.emit('progress', { user: cell.context.user, length: data.length })
  text(cell.context.user + ' has ' + cell.context.items.length + ' items')`,
  { bytes: { input: new Uint8Array([1, 2, 3]) }, context: { items: [1, 2], user: 'Ada' } },
)
console.log(cell.state.events)
cell.close()
```

```zig
// The source stays fixed. Only the context changes between cells.
var cell = try sandbox.js.spawn(
    \\import * as cell from 'zembed:cell'
    \\const data = cell.bytes.take('input')
    \\cell.emit('progress', { user: cell.context.user, length: data.length })
    \\text(cell.context.user + ' has ' + cell.context.items.length + ' items')
, .{
    .bytes = &.{.{ .name = "input", .data = &.{ 1, 2, 3 } }},
    .context = "{\"user\":\"Ada\",\"items\":[1,2]}",
});
defer cell.deinit();
```

```rust
// The source stays fixed. Only the context changes between cells.
let cell = sandbox.js.spawn_with(
    "import * as cell from 'zembed:cell'
    const data = cell.bytes.take('input')
    cell.emit('progress', { user: cell.context.user, length: data.length })
    text(cell.context.user + ' has ' + cell.context.items.length + ' items')",
    SpawnOptions::default()
        .bytes("input", [1, 2, 3])
        .context(json!({"user": "Ada", "items": [1, 2]})),
)?;
```

The cell reports a `progress` message with `{"user":"Ada","length":3}`, then the text `Ada has 2 items`.

> **Guest children**
>
> A script's own `sandbox.js.exec(source, { context })` call passes JSON context to its child under the same 1 MiB cap. It passes no bytes. The child's messages reach the host's listeners and hook in order with the parent's own.
