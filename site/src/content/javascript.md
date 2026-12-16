# Run JavaScript

`sandbox.js.exec(source, options?)` runs one JavaScript module to the end and returns its [result](#errors). A harness uses it for one-off scripts that need no state from an earlier run. [Exec and spawn](#exec-spawn) covers the manual alternative.

Each call creates a cell, runs it to the end and releases it. The module starts with fresh globals and may use top-level `await`. It reaches [tools](#guest-tools) within the sandbox's [permissions](#permissions) and [limits](#limits).

The guest calls `text(value)` and `image(dataUrl, detail?)` to produce output. `result.output` lists both kinds in emission order. `text` serializes objects and arrays as JSON. `image` takes a base64 data URL and a detail of `auto`, `low`, `high` or `original`, with `high` as the default.

A fresh run denies timers. A call to `setTimeout` stops it with `denied` and the tool `setTimeout`. Use a [session](#timers) for timers.

**Example: return a quote with `text`.** The guest passes an object, and `text` serializes it as JSON.

```ts
// Send a quote back to the host as JSON.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()

// [!code highlight:3]
const result = await sandbox.js.exec(
  'text({ units: 2, total: 2 * 21 })',
)
console.log(result.status, result.output)
// ok [{ text: '{"units":2,"total":42}', type: 'text' }]
```

```zig
// Send a quote back to the host as JSON.
// [!code highlight:4]
var result = try sandbox.js.exec(
    "text({ units: 2, total: 2 * 21 })",
    .{},
);
defer result.deinit();

std.debug.print("{s}\n", .{result.output[0].text});
// {"units":2,"total":42}
```

```rust
// Send a quote back to the host as JSON.
// [!code highlight:2]
let result =
    sandbox.js.exec("text({ units: 2, total: 2 * 21 })").await?;

assert_eq!(
    result.output,
    [zembed::Output::Text(r#"{"units":2,"total":42}"#.into())]
);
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
// [
//   {
//     dataUrl: 'data:image/png;base64,iVBORw0KGgo=',
//     detail: 'low',
//     type: 'image'
//   },
//   { text: 'Sales by month', type: 'text' }
// ]
```

```zig
// Emit a chart, then its caption.
// [!code highlight:4]
var result = try sandbox.js.exec(
    \\image('data:image/png;base64,iVBORw0KGgo=', 'low')
    \\text('Sales by month')
, .{});
defer result.deinit();

std.debug.print("{s} {s}\n", .{
    result.output[0].image.detail,
    result.output[1].text,
});
// low Sales by month
```

```rust
// Emit a chart, then its caption.
// [!code highlight:9]
let result = sandbox
    .js
    .exec(
        "
    image('data:image/png;base64,iVBORw0KGgo=', 'low')
    text('Sales by month')
",
    )
    .await?;

assert_eq!(
    result.output,
    [
        zembed::Output::Image {
            data_url: "data:image/png;base64,iVBORw0KGgo=".into(),
            detail: "low".into(),
        },
        zembed::Output::Text("Sales by month".into()),
    ]
);
```

The output holds the chart with detail `low`, then the caption `Sales by month`.

**Example: start each run with fresh globals.** The first run fills a cart, and the second run finds no `cart` global.

```ts
// The second run cannot read the first run's cart.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()

await sandbox.js.exec("globalThis.cart = ['tea']")
const next = await sandbox.js.exec('text(typeof cart)') // [!code highlight]
console.log(next.output) // [{ text: 'undefined', type: 'text' }]
```

```zig
// The second run cannot read the first run's cart.
var first = try sandbox.js.exec("globalThis.cart = ['tea']", .{});
defer first.deinit();
var next = try sandbox.js.exec("text(typeof cart)", .{}); // [!code highlight]
defer next.deinit();

std.debug.print("{s}\n", .{next.output[0].text}); // undefined
```

```rust
// The second run cannot read the first run's cart.
sandbox.js.exec("globalThis.cart = ['tea']").await?;
let next = sandbox.js.exec("text(typeof cart)").await?; // [!code highlight]

assert_eq!(next.output, [zembed::Output::Text("undefined".into())]);
```

The second run emits `undefined`. Use a [session](#sessions) to keep globals across turns.

> **Exec and spawn**
>
> `exec` is the automatic mode: it runs to the end without the harness. [Exec and spawn](#exec-spawn) compares it with manual `spawn` and shows what happens to a tool the sandbox lacks.
