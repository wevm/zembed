# Inputs

A cell reads JSON and binary data beside its source, so the host never interpolates values into code.

```mermaid
flowchart LR
  source["Source"] --> cell["Cell"]
  context["context · JSON"] -->|"cell.context"| cell
  bytes["bytes · handles"] -->|"cell.bytes.take"| cell
```

Pass `context` and `bytes` to `exec`, `spawn` or `session.create`. The guest imports `zembed:cell` to read them. A session shares its inputs across turns, and a [snapshot](#snapshots) keeps them. A child run from `tools.js.exec` receives only the inputs its parent passes.

**Context is frozen JSON of up to 1 MiB.** An assignment to it throws, and it reads `undefined` when the host passes none. A larger context fails with `invalid-limit` in TypeScript, `error.Limit` in Zig and `Error::Limit` in Rust. Swift throws `HostError.limit` from `exec` and `HostError.invalidLimit` from `spawn` and sessions.

**Example: read a cart from the context.** The source stays fixed, and only the context changes.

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

**Each byte handle is single use.** `take` returns a `Uint8Array` and deletes the handle. A cell holds at most 256 handles and 8 MiB.

**Example: measure an uploaded CSV file.** The script takes seven bytes of orders, then tries again.

```ts
// The script takes the handle once, and a second take throws.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()

// [!code highlight:12]
const cell = sandbox.js.spawn(
  `
  import * as cell from 'zembed:cell'
  const orders = cell.bytes.take('orders.csv')
  try {
    cell.bytes.take('orders.csv')
  } catch (error) {
    text(orders.length + ' ' + error.name)
  }
`,
  { bytes: { 'orders.csv': new TextEncoder().encode('Ada,42\n') } },
)

console.log(cell.state.events)
// [{ text: '7 TypeError', type: 'text' }]
```

```zig
// The script takes the handle once, and a second take throws.
// [!code highlight:11]
var cell = try sandbox.js.spawn(
    \\import * as cell from 'zembed:cell'
    \\const orders = cell.bytes.take('orders.csv')
    \\try {
    \\  cell.bytes.take('orders.csv')
    \\} catch (error) {
    \\  text(orders.length + ' ' + error.name)
    \\}
, .{ .bytes = &.{
    .{ .name = "orders.csv", .data = "Ada,42\n" },
} });
defer cell.deinit();

std.debug.print("{s}\n", .{cell.state().events[0].output.text});
// 7 TypeError
```

```rust
// The script takes the handle once, and a second take throws.
use zembed::{Event, Output, SpawnOptions};
// [!code highlight:12]
let cell = sandbox.js.spawn_with(
    "
    import * as cell from 'zembed:cell'
    const orders = cell.bytes.take('orders.csv')
    try {
      cell.bytes.take('orders.csv')
    } catch (error) {
      text(orders.length + ' ' + error.name)
    }
    ",
    SpawnOptions::default().bytes("orders.csv", b"Ada,42\n"),
)?;

assert_eq!(
    cell.state().events,
    [Event::Output(Output::Text("7 TypeError".into()))]
);
```

```swift
// The script takes the handle once, and a second take throws.
// [!code highlight:11]
let cell = try sandbox.js.spawn(
  """
  import * as cell from 'zembed:cell'
  const orders = cell.bytes.take('orders.csv')
  try {
    cell.bytes.take('orders.csv')
  } catch (error) {
    text(orders.length + ' ' + error.name)
  }
  """,
  SpawnOptions(bytes: ["orders.csv": Array("Ada,42\n".utf8)]))

precondition(cell.state.events == [.output(.text("7 TypeError"))])
```

The script prints `7 TypeError`: the file's length, then the error from the second take.

> **JSON or bytes**
>
> Use `context` for structured data and `bytes` for binary data. A number array in `context` costs up to eight heap bytes per byte.
