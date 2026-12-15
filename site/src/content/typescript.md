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

const source = 'const price: number = 21; text(price * 2)' // [!code highlight]
const result = await sandbox.js.exec(source)
console.log(result.output)
```

```zig
// Fresh runs accept type annotations by default.
const source = "const price: number = 21; text(price * 2)"; // [!code highlight]
var result = try sandbox.js.exec(source, .{});
defer result.deinit();

std.debug.print("{s}\n", .{result.output[0].text});
```

```rust
// Fresh runs accept type annotations by default.
let source = "const price: number = 21; text(price * 2)"; // [!code highlight]
let result = sandbox.js.exec(source).await?;

assert_eq!(result.output, [zembed::Output::Text("42".into())]);
```

The run emits `42`.

**Example: mix languages in a session.** A typed turn defines `quote`, and a plain JavaScript turn calls it.

```ts
// Define a typed quote, then call it from a JavaScript turn.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const session = sandbox.js.session.create()

const define = 'globalThis.quote = (units: number) => units * 21'
await session.exec(define, { language: 'ts' }) // [!code highlight]
const next = await session.exec('text(quote(2))')
console.log(next.output)
```

```zig
// Define a typed quote, then call it from a JavaScript turn.
var session = try sandbox.js.session.create(.{});
defer session.deinit();

const define = "globalThis.quote = (units: number) => units * 21";
var first = try session.exec(define, .{ .language = .ts }); // [!code highlight]
defer first.deinit();
var next = try session.exec("text(quote(2))", .{});
defer next.deinit();

std.debug.print("{s}\n", .{next.output[0].text});
```

```rust
// Define a typed quote, then call it from a JavaScript turn.
use zembed::{ExecOptions, Language};
let mut session = sandbox.js.new_session()?;

let define = "globalThis.quote = (units: number) => units * 21";
let typed = ExecOptions::default().language(Language::Ts); // [!code highlight]
session.exec_with(define, typed).await?;
let next = session.exec("text(quote(2))").await?;

assert_eq!(next.output, [zembed::Output::Text("42".into())]);
```

The second turn parses as JavaScript, calls `quote(2)` and emits `42`.

> **Typed images**
>
> `javascript({ typescript: false })` loads the smaller module without the TypeScript parser. A request for `language: 'ts'` on that module throws `unsupported-language`.
