# JavaScript

Install `javascript()` to run modules through `os.js`. The program supplies the interpreter, [libraries](#libraries) and [host tools](#tools). It also supports [TypeScript](#typescript) syntax for manual cells and session turns.

A cell holds one execution of a module. Each call to `os.js.exec` creates a fresh cell, runs it to completion and releases it.

Each fresh run starts with clean globals, zero clocks and the same random seed. Never use that seed for secrets. A module may use top-level `await`. Call `text` or `image` to return output.

|Execution mode|Entry point|Host receives|
|---|---|---|
|Automatic|`os.js.exec`|A terminal [receipt](#errors).|
|Automatic turn|`session.exec`|Output, writes and any guest error.|
|Manual|`os.js.spawn`|A live cell at its first stop.|
|Manual turn|`session.spawn`|A live turn inside the session.|

**Example: compare two fresh runs.**

```js
// Check which state crosses a run boundary.
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

await using os = await Os.create({ programs: [javascript()] })
await os.js.exec({ source: 'globalThis.count = 2' })
const next = await os.js.exec({
  source: 'text([typeof count, Date.now()])',
})
console.log(next.output)
```

```zig
// Each exec starts a fresh module.
var first = try os.js.exec(.{ .source = "globalThis.count = 2" });
defer first.deinit();
var next = try os.js.exec(.{
    .source = "text([typeof count, Date.now()])",
});
defer next.deinit();
std.debug.print("{s}\n", .{next.output[0].text});
```

```rust
// Each exec starts a fresh module.
os.js.exec(os::Exec {
    source: "globalThis.count = 2", ..Default::default()
}).await?;
let next = os.js.exec(os::Exec {
    source: "text([typeof count, Date.now()])", ..Default::default()
}).await?;
assert_eq!(next.output, [zembed::Output::Text(r#"["undefined",0]"#.into())]);
```

The second module emits `["undefined",0]`. It cannot read the first module’s `count`.

> **Ownership**
>
> A view exposes only fresh runs and further scopes. Keep the owner for sessions, manual cells, restore and shutdown.
