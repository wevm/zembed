# Binary inputs

A harness can pass binary data to a cell beside its source, such as an uploaded file or an image. Each named handle is single use, so a script reads it once and a restore never revives it.

Pass `bytes` to `sandbox.js.exec`, `sandbox.js.spawn` or `sandbox.js.session.create`, with one entry per name. The guest imports `zembed:cell` and calls `cell.bytes.take(name)`, which returns a `Uint8Array` and deletes the handle. A second take, an unknown name or another cell's name throws a `TypeError`.

Each cell accepts at most 256 handles and 8 MiB of names and data. Untaken handles stay in the cell's heap, so a [snapshot](#snapshots) keeps them, and a taken handle is gone for good. A script passes its child bytes with `tools.js.exec(source, { bytes })`, under the same bounds. The child receives a copy of each `Uint8Array`, and neither cell can take the other's handles.

|Input|TypeScript|Zig|Rust|Swift|
|---|---|---|---|---|
|Bytes|`bytes: { name: Uint8Array }`|`.bytes = &.{.{ .name, .data }}`|`bytes(name, data)` on `Exec` or `SpawnOptions`|`bytes: [name: data]` on `Exec` or `SpawnOptions`|
|Session bytes|`session.create({ bytes })`|`SessionOptions.bytes`|`SessionOptions::bytes`|`SessionOptions(bytes:)`|

**Example: measure an uploaded CSV file.** The host passes seven bytes of orders, and the script takes them once, then tries again.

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

The script prints `7 TypeError`: the seven bytes of the file, then the error from the second take.

> **JSON or bytes**
>
> Use [`context`](#inputs) for structured data and `bytes` for binary data. A number array in `context` costs up to eight heap bytes per byte.
