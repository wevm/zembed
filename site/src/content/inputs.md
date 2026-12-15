# Cell inputs

Attach data to one cell through options instead of source text. The guest imports `zembed:cell` to read it. The source stays fixed, so the host never escapes values into code.

`context` holds immutable JSON. The host serializes it apart from the source, up to 1 MiB. The guest reads `cell.context` deeply frozen, or `undefined` when the host passes none. Pass it to `js.spawn` or `js.session.create`. A session shares one context across its turns.

A snapshot keeps the context. A child that `sandbox.js.exec` starts never sees it, and neither does any other cell.

|Input|TypeScript|Zig|Rust|
|---|---|---|---|
|Context|`context: Json`|`.context` as JSON text|`SpawnOptions::context(Value)`|
|Oversize context|`invalid-limit`|`error.Limit`|`Error::Limit`|

**Example: read context in a cell.**

```js
// The source stays fixed. Only the context changes between cells.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const cell = sandbox.js.spawn(
  `import * as cell from 'zembed:cell'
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
    \\text(cell.context.user + ' has ' + cell.context.items.length + ' items')
, .{ .context = "{\"user\":\"Ada\",\"items\":[1,2]}" });
defer cell.deinit();
```

```rust
// The source stays fixed. Only the context changes between cells.
let cell = sandbox.js.spawn_with(
    "import * as cell from 'zembed:cell'
    text(cell.context.user + ' has ' + cell.context.items.length + ' items')",
    SpawnOptions::default().context(json!({"user": "Ada", "items": [1, 2]})),
)?;
```

The cell emits `Ada has 2 items` as a text event.

> **Fresh runs**
>
> `sandbox.js.exec` takes no context. Start a manual cell or a session to attach one.
