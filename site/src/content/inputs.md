# Cell inputs and messages

Attach data to one cell through options instead of source text, and receive messages without parsing output. The guest imports `zembed:cell` for both. The source stays fixed, so the host never escapes values into code.

`context` holds immutable JSON. The host serializes it apart from the source, up to 1 MiB. The guest reads `cell.context` deeply frozen, or `undefined` when the host passes none. Pass it to `js.spawn` or `js.session.create`. A session shares one context across its turns.

A snapshot keeps the context. A child that `sandbox.js.exec` starts never sees it, and neither does any other cell.

|Input|TypeScript|Zig|Rust|
|---|---|---|---|
|Context|`context: Json`|`.context` as JSON text|`SpawnOptions::context(Value)`|
|Oversize context|`invalid-limit`|`error.Limit`|`Error::Limit`|
|Message event|`{ type: 'message', name, data }`|`Event.message`|`Event::Message`|

`cell.emit(name, data)` sends a one-way message. The name is a non-empty string, and the data is a JSON value or `null` when omitted. A value that JSON cannot represent throws a `TypeError` in the guest. Messages keep their order among outputs, writes and calls.

A message arrives as a [`message` event](#events) in a manual cell's state or a session's listeners and `onEvent`. It never enters `Result.output`. In an automatic turn, its name and JSON count toward the output budget.

**Example: read context and send a message.**

```js
// The source stays fixed. Only the context changes between cells.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const cell = sandbox.js.spawn(
  `import * as cell from 'zembed:cell'
  cell.emit('progress', { user: cell.context.user })
  text(cell.context.user + ' has ' + cell.context.items.length + ' items')`,
  { context: { items: [1, 2], user: 'Ada' } },
)
console.log(cell.state.events)
cell.close()
```

```zig
// The source stays fixed. Only the context changes between cells.
var cell = try sandbox.js.spawn(
    \\import * as cell from 'zembed:cell'
    \\cell.emit('progress', { user: cell.context.user })
    \\text(cell.context.user + ' has ' + cell.context.items.length + ' items')
, .{ .context = "{\"user\":\"Ada\",\"items\":[1,2]}" });
defer cell.deinit();
```

```rust
// The source stays fixed. Only the context changes between cells.
let cell = sandbox.js.spawn_with(
    "import * as cell from 'zembed:cell'
    cell.emit('progress', { user: cell.context.user })
    text(cell.context.user + ' has ' + cell.context.items.length + ' items')",
    SpawnOptions::default().context(json!({"user": "Ada", "items": [1, 2]})),
)?;
```

The cell reports a `progress` message with `{"user":"Ada"}`, then the text `Ada has 2 items`.

> **Fresh runs**
>
> `sandbox.js.exec` takes no context and has no event channel, so its messages go nowhere. Start a manual cell or a session instead.
