# Run JavaScript

`sandbox.js.exec(source, options?)` runs one JavaScript module and returns its [result](#errors). A harness uses it for one-off scripts that need no state from an earlier run.

Each call creates a cell, runs it to the end and releases it. The module starts with fresh globals and may use top-level `await`. It reaches [tools](#guest-tools) within the sandbox's [permissions](#permissions) and [limits](#limits).

The guest calls `text(value)` and `image(dataUrl, detail?)` to produce output. `result.output` lists both kinds in emission order. `text` serializes objects and arrays as JSON. `image` takes a base64 data URL and a detail of `auto`, `low`, `high` or `original`, with `high` as the default.

A fresh run denies timers. A call to `setTimeout` stops it with `denied` and the tool `setTimeout`. Use a [session](#timers) for timers.

**Example: return a quote with `text`.** The guest passes an object, and `text` serializes it as JSON.

```ts
// Send a quote back to the host as JSON.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()

const source = 'text({ units: 2, total: 2 * 21 })' // [!code highlight]
const result = await sandbox.js.exec(source)
console.log(result.status, result.output)
```

```zig
// Send a quote back to the host as JSON.
const source = "text({ units: 2, total: 2 * 21 })"; // [!code highlight]
var result = try sandbox.js.exec(source, .{});
defer result.deinit();

std.debug.print("{s}\n", .{result.output[0].text});
```

```rust
// Send a quote back to the host as JSON.
let source = "text({ units: 2, total: 2 * 21 })"; // [!code highlight]
let result = sandbox.js.exec(source).await?;

let quote = r#"{"units":2,"total":42}"#;
assert_eq!(result.output, [zembed::Output::Text(quote.into())]);
```

The run ends with `ok` and one text item, `{"units":2,"total":42}`.

**Example: emit a chart with a caption.** The output keeps the image and the text in the order the guest emits them.

```ts
// Emit a chart, then its caption.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()

// [!code highlight:4]
const result = await sandbox.js.exec(`
  image('data:image/png;base64,iVBORw0KGgo=', 'low')
  text('Sales by month')
`)
console.log(result.output)
```

```zig
// Emit a chart, then its caption.
// [!code highlight:4]
var result = try sandbox.js.exec(
    \\image('data:image/png;base64,iVBORw0KGgo=', 'low')
    \\text('Sales by month')
, .{});
defer result.deinit();

const chart = result.output[0].image;
const caption = result.output[1].text;
std.debug.print("{s} {s}\n", .{ chart.detail, caption });
```

```rust
// Emit a chart, then its caption.
// [!code highlight:5]
let source = "
    image('data:image/png;base64,iVBORw0KGgo=', 'low')
    text('Sales by month')
";
let result = sandbox.js.exec(source).await?;

let chart = zembed::Output::Image {
    data_url: "data:image/png;base64,iVBORw0KGgo=".into(),
    detail: "low".into(),
};
let caption = zembed::Output::Text("Sales by month".into());
assert_eq!(result.output, [chart, caption]);
```

The output holds the chart with detail `low`, then the caption `Sales by month`.

**Example: start each run with fresh globals.** The first run fills a cart, and the second run finds no `cart` global.

```ts
// The second run cannot read the first run's cart.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()

await sandbox.js.exec("globalThis.cart = ['tea']")
const next = await sandbox.js.exec('text(typeof cart)') // [!code highlight]
console.log(next.output)
```

```zig
// The second run cannot read the first run's cart.
var first = try sandbox.js.exec("globalThis.cart = ['tea']", .{});
defer first.deinit();
var next = try sandbox.js.exec("text(typeof cart)", .{}); // [!code highlight]
defer next.deinit();

std.debug.print("{s}\n", .{next.output[0].text});
```

```rust
// The second run cannot read the first run's cart.
sandbox.js.exec("globalThis.cart = ['tea']").await?;
let next = sandbox.js.exec("text(typeof cart)").await?; // [!code highlight]

let expected = zembed::Output::Text("undefined".into());
assert_eq!(next.output, [expected]);
```

The second run emits `undefined`. Use a [session](#sessions) to keep globals across turns.

> **Execution modes**
>
> `exec` runs to the end without host involvement. [Sessions](#sessions) keep a realm across turns, and [manual cells](#manual) stop at each tool call for the host to settle.
