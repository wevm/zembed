# TypeScript

A harness can send TypeScript to a cell without a build step. The cell erases the types and runs the remaining JavaScript.

Every run, manual cell and session turn accepts JavaScript and erasable TypeScript by default. Erasable syntax covers annotations, interfaces and type aliases. Enums and parameter properties need code generation, so the cell rejects them.

Pass `typescript: false` to `sandbox.js.spawn`, `session.spawn` or `session.exec` to parse one module as plain JavaScript. Zig takes `.typescript = false`, Rust takes `.typescript(false)`, and Swift takes `typescript: false` on `SpawnOptions` or `TurnOptions`. Register `javascript({ typescript: false })` from `zembed/tools` to make plain JavaScript the default.

The cell never checks types. Run a type checker on the host when the harness needs diagnostics.

**Example: run a typed module.** The source annotates `price` as a `number`, and the cell erases the annotation before the run.

```ts
// Fresh runs accept type annotations by default.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()

// [!code highlight:3]
const result = await sandbox.js.exec(
  'const price: number = 21; text(price * 2)',
)
console.log(result.output) // [{ text: '42', type: 'text' }]
```

```zig
// Fresh runs accept type annotations by default.
// [!code highlight:4]
var result = try sandbox.js.exec(
    "const price: number = 21; text(price * 2)",
    .{},
);
defer result.deinit();

std.debug.print("{s}\n", .{result.output[0].text}); // 42
```

```rust
// Fresh runs accept type annotations by default.
// [!code highlight:4]
let result = sandbox
    .js
    .exec("const price: number = 21; text(price * 2)")
    .await?;

assert_eq!(result.output, [zembed::Output::Text("42".into())]);
```

```swift
// Fresh runs accept type annotations by default.
// [!code highlight:2]
let result = try await sandbox.js.exec(
  "const price: number = 21; text(price * 2)")

precondition(result.output == [.text("42")])
```

The run emits `42`.

**Example: mix languages in a session.** A typed turn defines `quote`, and a turn that opts out of TypeScript calls it.

```ts
// Define a typed quote, then call it from a JavaScript turn.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const session = sandbox.js.session.create()

// [!code highlight:6]
await session.exec(
  'globalThis.quote = (units: number) => units * 21',
)
const next = await session.exec('text(quote(2))', {
  typescript: false,
})
console.log(next.output) // [{ text: '42', type: 'text' }]
```

```zig
// Define a typed quote, then call it from a JavaScript turn.
var session = try sandbox.js.session.create(.{});
defer session.deinit();

// [!code highlight:4]
var first = try session.exec(
    "globalThis.quote = (units: number) => units * 21",
    .{},
);
defer first.deinit();
var next = try session.exec("text(quote(2))", .{ .typescript = false });
defer next.deinit();

std.debug.print("{s}\n", .{next.output[0].text}); // 42
```

```rust
// Define a typed quote, then call it from a JavaScript turn.
use zembed::ExecOptions;
let mut session = sandbox.js.new_session()?;

// [!code highlight:9]
session
    .exec("globalThis.quote = (units: number) => units * 21")
    .await?;
let next = session
    .exec_with(
        "text(quote(2))",
        ExecOptions::default().typescript(false),
    )
    .await?;

assert_eq!(next.output, [zembed::Output::Text("42".into())]);
```

```swift
// Define a typed quote, then call it from a JavaScript turn.
let session = try sandbox.js.session.create()

// [!code highlight:4]
_ = try await session.exec(
  "globalThis.quote = (units: number) => units * 21")
let next = try await session.exec(
  "text(quote(2))", TurnOptions(typescript: false))

precondition(next.output == [.text("42")])
```

The second turn parses as JavaScript, calls `quote(2)` and emits `42`.

> **Typed images**
>
> `javascript({ typescript: false })` loads the smaller module without the TypeScript parser. A request for `typescript: true` on that module throws `unsupported-language`.
