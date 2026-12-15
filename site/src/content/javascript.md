# Run JavaScript

`sandbox.js.exec(source, options?)` runs one JavaScript module and returns its [result](#errors). A harness uses it for one-off scripts that need no state from an earlier run.

Each call creates a cell, runs it to the end and releases it. The module starts with fresh globals and may use top-level `await`. It reaches [tools](#guest-tools) within the sandbox's [permissions](#permissions) and [limits](#limits).

The guest calls `text(value)` and `image(dataUrl, detail?)` to produce output. `result.output` lists both kinds in emission order. `text` serializes objects and arrays as JSON. `image` takes a base64 data URL and a detail of `auto`, `low`, `high` or `original`, with `high` as the default.

A fresh run denies timers. A call to `setTimeout` stops it with `denied` and the tool `setTimeout`. Use a [session](#timers) for timers.

**Example: return a value with `text`.**

```ts
// Send a JSON value back to the host.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const result = await sandbox.js.exec('text({ answer: 6 * 7 })')
console.log(result.status, result.output)
```

```zig
// Send a JSON value back to the host.
var result = try sandbox.js.exec("text({ answer: 6 * 7 })", .{});
defer result.deinit();
std.debug.print("{s}\n", .{result.output[0].text});
```

```rust
// Send a JSON value back to the host.
let result = sandbox.js.exec("text({ answer: 6 * 7 })").await?;
assert_eq!(result.output, [zembed::Output::Text(r#"{"answer":42}"#.into())]);
```

The run ends with `ok` and one text item, `{"answer":42}`.

**Example: emit an image.**

```ts
// Emit an image, then a text item.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const result = await sandbox.js.exec(`
  image('data:image/png;base64,iVBORw0KGgo=', 'low')
  text('done')
`)
console.log(result.output)
```

```zig
// Emit an image, then a text item.
var result = try sandbox.js.exec(
    \\image('data:image/png;base64,iVBORw0KGgo=', 'low')
    \\text('done')
, .{});
defer result.deinit();
std.debug.print("{s} {s}\n", .{ result.output[0].image.detail, result.output[1].text });
```

```rust
// Emit an image, then a text item.
let result = sandbox.js.exec("image('data:image/png;base64,iVBORw0KGgo=', 'low'); text('done')").await?;
assert_eq!(result.output, [
    zembed::Output::Image {
        data_url: "data:image/png;base64,iVBORw0KGgo=".into(),
        detail: "low".into(),
    },
    zembed::Output::Text("done".into()),
]);
```

The output holds the image with detail `low`, then the text `done`, in the order the guest emitted them.

**Example: start each run with fresh globals.**

```ts
// The second run cannot read the first run's global.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
await sandbox.js.exec('globalThis.count = 2')
const next = await sandbox.js.exec('text(typeof count)')
console.log(next.output)
```

```zig
// The second run cannot read the first run's global.
var first = try sandbox.js.exec("globalThis.count = 2", .{});
defer first.deinit();
var next = try sandbox.js.exec("text(typeof count)", .{});
defer next.deinit();
std.debug.print("{s}\n", .{next.output[0].text});
```

```rust
// The second run cannot read the first run's global.
sandbox.js.exec("globalThis.count = 2").await?;
let next = sandbox.js.exec("text(typeof count)").await?;
assert_eq!(next.output, [zembed::Output::Text("undefined".into())]);
```

The second run emits `undefined`. Use a [session](#sessions) to keep globals across turns.

> **Execution modes**
>
> `exec` runs to the end without host involvement. [Sessions](#sessions) keep a realm across turns, and [manual cells](#manual) stop at each tool call for the host to settle.
