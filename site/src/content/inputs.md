# Cell inputs

A harness can pass JSON data to a cell beside its source. The source stays fixed, so the host never escapes or interpolates values into code.

Pass `context` to `sandbox.js.exec`, `sandbox.js.spawn` or `sandbox.js.session.create`. The host serializes it apart from the source, up to 1 MiB. A larger context fails with `invalid-limit` in TypeScript, `error.Limit` in Zig and `Error::Limit` in Rust.

The guest imports `zembed:cell` and reads `cell.context`. The value is deeply frozen, so an assignment to it throws. It reads `undefined` when the host passes no context.

A session shares one context across all its turns. A [snapshot](#snapshots) keeps the context. A child run that the guest starts with `sandbox.js.exec` does not inherit it, and no other cell sees it. The guest passes a child its own with `sandbox.js.exec(source, { context })`, under the same 1 MiB cap.

|Input|TypeScript|Zig|Rust|
|---|---|---|---|
|Context|`context: Json`|`.context` as JSON text|`context(Value)` on `Exec` or `SpawnOptions`|
|Session context|`session.create({ context })`|`SessionOptions.context`|`SessionOptions::context(Value)`|
|Oversize context|`invalid-limit`|`error.Limit`|`Error::Limit`|

**Example: read the context.**

```ts
// The source stays fixed. Only the context changes between cells.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const cell = sandbox.js.spawn(
  `import * as cell from 'zembed:cell'
  text(cell.context.user + ' has ' + cell.context.items.length + ' items')`,
  { context: { items: [1, 2], user: 'Ada' } },
)
try {
  console.log(cell.state.status, cell.state.events)
} finally {
  cell.close()
}
```

```zig
// The source stays fixed. Only the context changes between cells.
var cell = try sandbox.js.spawn(
    \\import * as cell from 'zembed:cell'
    \\text(cell.context.user + ' has ' + cell.context.items.length + ' items')
, .{ .context = "{\"user\":\"Ada\",\"items\":[1,2]}" });
defer cell.deinit();
std.debug.print("{s}\n", .{cell.state().events[0].output.text});
```

```rust
// The source stays fixed. Only the context changes between cells.
use zembed::{SpawnOptions, json};
let cell = sandbox.js.spawn_with(
    "import * as cell from 'zembed:cell'
    text(cell.context.user + ' has ' + cell.context.items.length + ' items')",
    SpawnOptions::default().context(json!({"user": "Ada", "items": [1, 2]})),
)?;
assert_eq!(
    cell.state().events,
    [zembed::Event::Output(zembed::Output::Text("Ada has 2 items".into()))]
);
```

The cell ends with `ok` and emits `Ada has 2 items`.

> **Binary data**
>
> Pass binary data with [`bytes`](#bytes) instead of a number array in `context`.
