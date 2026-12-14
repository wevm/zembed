# TypeScript

Select the typed image with `typescript: true` in the JavaScript host. Native hosts include both parsers. Choose the language for each turn or manual cell. A later JavaScript turn can use the same functions.

The parser erases annotations. Run a separate type checker for static diagnostics. For a single typed module, use `os.js.spawn` with the same language option.

**Example: share a function across languages.**

```js
// Define a typed function and call it from JavaScript.
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

await using os = await Os.create({
  programs: [javascript({ typescript: true })],
})
const session = os.js.session.create()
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
var session = try os.js.session.create(.{});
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
use zembed::{ExecOptions, Language, TurnOptions};
let mut session = os.js.session().create(Default::default())?;
session.exec(ExecOptions {
    spawn: TurnOptions {
        language: Language::Ts,
        source: "globalThis.total = (n: number) => n * 21",
        ..Default::default()
    }, ..Default::default()
}).await?;
let next = session.spawn(TurnOptions {
    source: "text(total(2))", ..Default::default()
})?;
assert_eq!(next.state().status, zembed::Status::Done);
```

The second turn calls `total(2)` and emits `42`.

> **Syntax selection**
>
> Fresh `os.js.exec` accepts JavaScript source only. A request for TypeScript on an untyped cell image raises `unsupported-language`.
