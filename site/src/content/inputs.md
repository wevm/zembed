# Cell inputs

A harness can pass JSON data to a cell beside its source. The source stays fixed, so the host never escapes or interpolates values into code.

Pass `context` to `sandbox.js.exec`, `sandbox.js.spawn` or `sandbox.js.session.create`. The host serializes it apart from the source, up to 1 MiB. A larger context fails with `invalid-limit` in TypeScript, `error.Limit` in Zig, `Error::Limit` in Rust and `HostError.limit` in Swift.

The guest imports `zembed:cell` and reads `cell.context`. The value is deeply frozen, so an assignment to it throws. It reads `undefined` when the host passes no context.

A session shares one context across all its turns. A [snapshot](#snapshots) keeps the context. A child run that the guest starts with `tools.js.exec` does not inherit it, and no other cell sees it. The guest passes a child its own with `tools.js.exec(source, { context })`, under the same 1 MiB cap.

|Input|TypeScript|Zig|Rust|Swift|
|---|---|---|---|---|
|Context|`context: Json`|`.context` as JSON text|`context(Value)` on `Exec` or `SpawnOptions`|`context:` on `Exec` or `SpawnOptions`|
|Session context|`session.create({ context })`|`SessionOptions.context`|`SessionOptions::context(Value)`|`SessionOptions(context:)`|
|Oversize context|`invalid-limit`|`error.Limit`|`Error::Limit`|`HostError.limit`|

**Example: read a cart from the context.** The source never changes, and each cell reads its customer and items from `cell.context`.

```ts
// The source stays fixed. Only the context changes between cells.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()

// [!code highlight:8]
const cell = sandbox.js.spawn(
  `
  import * as cell from 'zembed:cell'
  const { customer, items } = cell.context
  text(customer + ' has ' + items.length + ' items')
`,
  { context: { customer: 'Ada', items: ['tea', 'scones'] } },
)

console.log(cell.state.status, cell.state.events)
// ok [{ text: 'Ada has 2 items', type: 'text' }]
```

```zig
// The source stays fixed. Only the context changes between cells.
// [!code highlight:7]
var cell = try sandbox.js.spawn(
    \\import * as cell from 'zembed:cell'
    \\const { customer, items } = cell.context
    \\text(customer + ' has ' + items.length + ' items')
, .{ .context =
    \\{"customer":"Ada","items":["tea","scones"]}
});
defer cell.deinit();

std.debug.print("{s}\n", .{cell.state().events[0].output.text});
// Ada has 2 items
```

```rust
// The source stays fixed. Only the context changes between cells.
use zembed::{Event, Output, SpawnOptions, json};
// [!code highlight:10]
let cell = sandbox.js.spawn_with(
    "
    import * as cell from 'zembed:cell'
    const { customer, items } = cell.context
    text(customer + ' has ' + items.length + ' items')
    ",
    SpawnOptions::default().context(
        json!({"customer": "Ada", "items": ["tea", "scones"]}),
    ),
)?;

assert_eq!(
    cell.state().events,
    [Event::Output(Output::Text("Ada has 2 items".into()))]
);
```

```swift
// The source stays fixed. Only the context changes between cells.
// [!code highlight:8]
let cell = try sandbox.js.spawn(
  """
  import * as cell from 'zembed:cell'
  const { customer, items } = cell.context
  text(customer + ' has ' + items.length + ' items')
  """,
  SpawnOptions(
    context: ["customer": "Ada", "items": ["tea", "scones"]]))

precondition(
  cell.state.events == [.output(.text("Ada has 2 items"))])
```

The cell ends with `ok` and emits `Ada has 2 items`.

> **Binary data**
>
> Pass binary data with [`bytes`](#bytes) instead of a number array in `context`.
