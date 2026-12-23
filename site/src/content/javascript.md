# Run JavaScript

`sandbox.js.exec` runs one JavaScript module in a fresh cell and returns its [result](#errors).

```mermaid
flowchart LR
  source["Source"] --> cell["Cell"]
  cell -->|"last expression"| value["value"]
  cell -->|"text, image"| output["output"]
  cell -->|"console"| logs["logs"]
```

The module starts with fresh globals and may use top-level `await`. Its top-level `return` or last expression becomes `result.value`, as JSON. `text` and `image` emit the items the model reads, in order. `console` writes lines to `result.logs`.

**Example: return a quote.** The module's last expression is an object.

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

The run ends with `ok`, the value `{"units":2,"total":42}` and the log line `pricing`.

**Example: emit a chart with a caption.** The output keeps the order of the guest's calls.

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

**Example: start each run with fresh globals.** The first run sets a `cart` global.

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

The second run emits `undefined`. A [session](#sessions) keeps globals across turns.

**Await what a timer settles.** `setTimeout` fires at its deadline. A run ends once no promise remains pending and drops timers that have not fired.

**Example: back off before a retry.** The guest awaits a promise that a 10 ms timer settles.

```ts
// Back off for 10 ms, then report the retry.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const session = sandbox.js.session.create()

// [!code highlight:4]
const result = await session.exec(`
  await new Promise((resolve) => setTimeout(resolve, 10))
  text('retrying')
`)
console.log(result.output) // [{ text: 'retrying', type: 'text' }]
```

```zig
// Back off for 10 ms, then report the retry.
var session = try sandbox.js.session.create(.{});
defer session.deinit();

// [!code highlight:4]
var result = try session.exec(
    \\await new Promise((resolve) => setTimeout(resolve, 10))
    \\text('retrying')
, .{});
defer result.deinit();

std.debug.print("{s}\n", .{result.output[0].text}); // retrying
```

```rust
// Back off for 10 ms, then report the retry.
let mut session = sandbox.js.new_session()?;

// [!code highlight:8]
let result = session
    .exec(
        "
        await new Promise((resolve) => setTimeout(resolve, 10))
        text('retrying')
        ",
    )
    .await?;

assert_eq!(
    result.output,
    [zembed::Output::Text("retrying".into())]
);
```

```swift
// Back off for 10 ms, then report the retry.
let session = try sandbox.js.session.create()

// [!code highlight:5]
let result = try await session.exec(
  """
  await new Promise((resolve) => setTimeout(resolve, 10))
  text('retrying')
  """)

precondition(result.output == [.text("retrying")])
```

The turn emits `retrying` once the timer fires.

> **Manual timers**
>
> A [manual cell](#manual) fires timers in its `for await` loop. With `timers: 'manual'`, each arrives as a `timer` call, which the host resolves with `null` at its deadline.
