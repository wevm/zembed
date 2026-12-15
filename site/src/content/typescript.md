# TypeScript

A harness can send TypeScript to a cell without a build step. The cell erases the types and runs the remaining JavaScript.

Fresh `sandbox.js.exec` runs accept JavaScript and erasable TypeScript by default. Register `javascript({ typescript: false })` from `zembed/tools` to accept JavaScript alone. Erasable syntax covers annotations, interfaces and type aliases. Enums and parameter properties need code generation, so the cell rejects them.

Manual cells and session turns default to JavaScript. Pass `language: 'ts'` to `sandbox.js.spawn`, `session.spawn` or `session.exec` for each typed module. Zig takes `.language = .ts` and Rust takes `Language::Ts`.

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

The run emits `42`.

**Example: mix languages in a session.** A typed turn defines `quote`, and a plain JavaScript turn calls it.

```ts
// Define a typed quote, then call it from a JavaScript turn.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const session = sandbox.js.session.create()

// [!code highlight:4]
await session.exec(
  'globalThis.quote = (units: number) => units * 21',
  { language: 'ts' },
)
const next = await session.exec('text(quote(2))')
console.log(next.output) // [{ text: '42', type: 'text' }]
```

```zig
// Define a typed quote, then call it from a JavaScript turn.
var session = try sandbox.js.session.create(.{});
defer session.deinit();

// [!code highlight:4]
var first = try session.exec(
    "globalThis.quote = (units: number) => units * 21",
    .{ .language = .ts },
);
defer first.deinit();
var next = try session.exec("text(quote(2))", .{});
defer next.deinit();

std.debug.print("{s}\n", .{next.output[0].text}); // 42
```

```rust
// Define a typed quote, then call it from a JavaScript turn.
use zembed::{ExecOptions, Language};
let mut session = sandbox.js.new_session()?;

// [!code highlight:6]
session
    .exec_with(
        "globalThis.quote = (units: number) => units * 21",
        ExecOptions::default().language(Language::Ts),
    )
    .await?;
let next = session.exec("text(quote(2))").await?;

assert_eq!(next.output, [zembed::Output::Text("42".into())]);
```

The second turn parses as JavaScript, calls `quote(2)` and emits `42`.

> **Typed images**
>
> `javascript({ typescript: false })` loads the smaller module without the TypeScript parser. A request for `language: 'ts'` on that module throws `unsupported-language`.
