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

**Example: read a cart from the context.** The source never changes, and each cell reads its customer and items from `cell.context`.

```ts
// The source stays fixed. Only the context changes between cells.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const source = `
  import * as cell from 'zembed:cell'
  const { customer, items } = cell.context
  text(customer + ' has ' + items.length + ' items')
`

const context = { customer: 'Ada', items: ['tea', 'scones'] }
const cell = sandbox.js.spawn(source, { context }) // [!code highlight]

console.log(cell.state.status, cell.state.events)
```

```zig
// The source stays fixed. Only the context changes between cells.
const source =
    \\import * as cell from 'zembed:cell'
    \\const { customer, items } = cell.context
    \\text(customer + ' has ' + items.length + ' items')
;

const context =
    \\{"customer":"Ada","items":["tea","scones"]}
;
var cell = try sandbox.js.spawn(source, .{ .context = context }); // [!code highlight]
defer cell.deinit();

std.debug.print("{s}\n", .{cell.state().events[0].output.text});
```

```rust
// The source stays fixed. Only the context changes between cells.
use zembed::{SpawnOptions, json};
let source = "
    import * as cell from 'zembed:cell'
    const { customer, items } = cell.context
    text(customer + ' has ' + items.length + ' items')
";

let context =
    json!({"customer": "Ada", "items": ["tea", "scones"]});
let options = SpawnOptions::default().context(context); // [!code highlight]
let cell = sandbox.js.spawn_with(source, options)?;

let output = zembed::Output::Text("Ada has 2 items".into());
assert_eq!(cell.state().events, [zembed::Event::Output(output)]);
```

The cell ends with `ok` and emits `Ada has 2 items`.

> **Binary data**
>
> Pass binary data with [`bytes`](#bytes) instead of a number array in `context`.
