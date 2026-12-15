# Binary inputs

A harness can pass binary data to a cell beside its source, such as an uploaded file or an image. Each named handle is single use, so a script reads it once and a restore never revives it.

Pass `bytes` to `sandbox.js.exec`, `sandbox.js.spawn` or `sandbox.js.session.create`, with one entry per name. The guest imports `zembed:cell` and calls `cell.bytes.take(name)`, which returns a `Uint8Array` and deletes the handle. A second take, an unknown name or another cell's name throws a `TypeError`.

Each cell accepts at most 256 handles and 8 MiB of names and data. Untaken handles stay in the cell's heap, so a [snapshot](#snapshots) keeps them, and a taken handle is gone for good. A script passes its child bytes with `sandbox.js.exec(source, { bytes })`, under the same bounds. The child receives a copy of each `Uint8Array`, and neither cell can take the other's handles.

|Input|TypeScript|Zig|Rust|
|---|---|---|---|
|Bytes|`bytes: { name: Uint8Array }`|`.bytes = &.{.{ .name, .data }}`|`bytes(name, data)` on `Exec` or `SpawnOptions`|
|Session bytes|`session.create({ bytes })`|`SessionOptions.bytes`|`SessionOptions::bytes`|

**Example: measure an upload.** The host passes three bytes, and the script reads them once.

```ts
// The script takes the handle once, and a second take throws.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const cell = sandbox.js.spawn(
  `import * as cell from 'zembed:cell'
  const data = cell.bytes.take('upload')
  let again = 'taken'
  try {
    cell.bytes.take('upload')
  } catch (error) {
    again = error.name
  }
  text(data.length + ' ' + again)`,
  { bytes: { upload: new Uint8Array([1, 2, 3]) } },
)
console.log(cell.state.events)
cell.close()
```

```zig
// The script takes the handle once, and a second take throws.
var cell = try sandbox.js.spawn(
    \\import * as cell from 'zembed:cell'
    \\const data = cell.bytes.take('upload')
    \\let again = 'taken'
    \\try {
    \\  cell.bytes.take('upload')
    \\} catch (error) {
    \\  again = error.name
    \\}
    \\text(data.length + ' ' + again)
, .{ .bytes = &.{.{ .name = "upload", .data = &.{ 1, 2, 3 } }} });
defer cell.deinit();
try std.testing.expectEqualStrings("3 TypeError", cell.state().events[0].output.text);
```

```rust
// The script takes the handle once, and a second take throws.
let cell = sandbox.js.spawn_with(
    "import * as cell from 'zembed:cell'
    const data = cell.bytes.take('upload')
    let again = 'taken'
    try {
      cell.bytes.take('upload')
    } catch (error) {
      again = error.name
    }
    text(data.length + ' ' + again)",
    zembed::SpawnOptions::default().bytes("upload", [1, 2, 3]),
)?;
let expected = zembed::Event::Output(zembed::Output::Text("3 TypeError".into()));
assert_eq!(cell.state().events, [expected]);
```

The script prints `3 TypeError`: three bytes, then the error from the second take.

> **JSON or bytes**
>
> Use [`context`](#inputs) for structured data and `bytes` for binary data. A number array in `context` costs up to eight heap bytes per byte.
