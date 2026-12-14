# TypeScript

Fresh `sandbox.js.exec` runs accept JavaScript and erasable TypeScript by default. Register `javascript({ typescript: false })` from `zembed/programs` for JavaScript alone.

Manual cells and session turns default to JavaScript. Pass `language: 'ts'` to `sandbox.js.spawn`, `session.spawn` or `session.exec` for each typed module. Run a separate type checker for static diagnostics.

**Example: share a function across languages.**

```js
// Define a typed function and call it from JavaScript.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const session = sandbox.js.session.create()
try {
  await session.exec({
    language: 'ts',
    source: 'globalThis.total = (n: number) => n * 21',
  })
  console.log((await session.exec({ source: 'text(total(2))' })).output)
} finally {
  session.close()
}
```

```zig
// Switch syntax without changing the realm.
var session = try sandbox.js.session.create(.{});
defer session.deinit();
var first = try session.exec(.{
    .language = .ts,
    .source = "globalThis.total = (n: number) => n * 21",
});
defer first.deinit();
var next = try session.exec(.{ .source = "text(total(2))" });
defer next.deinit();
std.debug.print("{s}\n", .{next.output[0].text});
```

```rust
// The second turn defaults to JavaScript.
use zembed::{ExecOptions, Language};
let mut session = sandbox.js.new_session()?;
session.exec(
    ExecOptions::from("globalThis.total = (n: number) => n * 21").language(Language::Ts),
).await?;
let next = session.spawn("text(total(2))")?;
assert_eq!(next.state().status, zembed::Status::Done);
```

The second turn calls `total(2)` and emits `42`.

> **Syntax selection**
>
> A request for TypeScript on an untyped cell image raises `unsupported-language`.
