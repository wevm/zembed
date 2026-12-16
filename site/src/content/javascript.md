# Run JavaScript

`sandbox.js.exec(source, options?)` runs one JavaScript module to the end and returns its [result](#errors). A harness uses it for one-off scripts that need no state from an earlier run. [Exec and spawn](#exec-spawn) covers the manual alternative.

Each call creates a cell, runs it to the end and releases it. The module starts with fresh globals and may use top-level `await`. It reaches [tools](#guest-tools) within the sandbox's [permissions](#permissions) and [limits](#limits).

A top-level `return`, or else the module's last expression statement, sets `result.value`, which crosses as JSON. A promise there is awaited first. A value that `JSON.stringify` omits, such as a function, leaves no value, and one it refuses, such as a BigInt or a cycle, fails the run with a `TypeError`.

The guest calls `text(value)` and `image(dataUrl, detail?)` for content the model reads. `result.output` lists every item in emission order. `text` serializes objects and arrays as JSON. `image` takes a base64 data URL and a detail of `auto`, `low`, `high` or `original`, with `high` as the default. Codex's `audio`, `generatedImage` and `content` add their items too, and `notify(text)` emits a `notice` event.

`console.log`, `info`, `warn`, `error` and `debug` write lines to `result.logs`, apart from the output. Each line joins its arguments with spaces and prints an error with its stack.

A fresh run fires [timers](#timers). It ends once no promise remains pending and drops a timer that has not fired.

**Example: return a quote.** The module's last expression is an object, and `result.value` holds it.

```ts
// Return a quote to the host as JSON.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()

// [!code highlight:3]
const result = await sandbox.js.exec(
  'console.log("pricing"); ({ units: 2, total: 2 * 21 })',
)
console.log(result.status, result.value, result.logs)
// ok { units: 2, total: 42 } [{ level: 'log', text: 'pricing' }]
```

```zig
// Return a quote to the host as JSON.
// [!code highlight:4]
var result = try sandbox.js.exec(
    "console.log('pricing'); ({ units: 2, total: 2 * 21 })",
    .{},
);
defer result.deinit();

std.debug.print("{s} {s}\n", .{ result.value.?, result.logs[0].text });
// {"units":2,"total":42} pricing
```

```rust
// Return a quote to the host as JSON.
// [!code highlight:3]
let result = sandbox
    .js
    .exec("console.log('pricing'); ({ units: 2, total: 2 * 21 })")
    .await?;

assert_eq!(
    result.value,
    Some(serde_json::json!({ "units": 2, "total": 42 }))
);
assert_eq!(result.logs[0].text, "pricing");
```

```swift
// Return a quote to the host as JSON.
// [!code highlight:2]
let result = try await sandbox.js.exec(
  "console.log('pricing'); ({ units: 2, total: 2 * 21 })")

precondition(result.value == ["units": 2, "total": 42])
precondition(result.logs[0].text == "pricing")
```

The run ends with `ok`, the value `{"units":2,"total":42}`, one log line and no output items.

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

```swift
// Emit a chart, then its caption.
// [!code highlight:5]
let result = try await sandbox.js.exec(
  """
  image('data:image/png;base64,iVBORw0KGgo=', 'low')
  text('Sales by month')
  """)

precondition(
  result.output == [
    .image(
      dataUrl: "data:image/png;base64,iVBORw0KGgo=", detail: "low"),
    .text("Sales by month"),
  ])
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

```swift
// The second run cannot read the first run's cart.
_ = try await sandbox.js.exec("globalThis.cart = ['tea']")
let next = try await sandbox.js.exec("text(typeof cart)") // [!code highlight]

precondition(next.output == [.text("undefined")])
```

The second run emits `undefined`. Use a [session](#sessions) to keep globals across turns.

> **Exec and spawn**
>
> `exec` is the automatic mode: it runs to the end without the harness. [Exec and spawn](#exec-spawn) compares it with manual `spawn` and shows what happens to a tool the sandbox lacks.
