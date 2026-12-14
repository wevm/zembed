# JavaScript

Run modules through `sandbox.js`. The default JavaScript program supplies the interpreter and [libraries](#libraries). Register [custom programs](#programs) alongside JavaScript. Fresh runs accept erasable [TypeScript](#typescript) syntax.

A cell holds one execution of a module. Each call to `sandbox.js.exec` creates a fresh cell, runs it to completion and releases it.

Each fresh run starts with clean globals, zero clocks and the same random seed. Never use that seed for secrets. A module may use top-level `await`. Call `text` or `image` to return output.

|Execution mode|Entry point|Host receives|
|---|---|---|
|Automatic|`sandbox.js.exec`|A terminal [receipt](#errors).|
|Automatic turn|`session.exec`|Output, writes and any guest error.|
|Manual|`sandbox.js.spawn`|A live cell at its first stop.|
|Manual turn|`session.spawn`|A live turn inside the session.|

**Example: compare two fresh runs.**

```js
// Check which state crosses a run boundary.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
await sandbox.js.exec({ source: 'globalThis.count = 2' })
const next = await sandbox.js.exec({
  source: 'text([typeof count, Date.now()])',
})
console.log(next.output)
```

```zig
// Each exec starts a fresh module.
var first = try sandbox.js.exec(.{ .source = "globalThis.count = 2" });
defer first.deinit();
var next = try sandbox.js.exec(.{
    .source = "text([typeof count, Date.now()])",
});
defer next.deinit();
std.debug.print("{s}\n", .{next.output[0].text});
```

```rust
// Each exec starts a fresh module.
sandbox.js.exec("globalThis.count = 2").await?;
let next = sandbox.js.exec("text([typeof count, Date.now()])").await?;
assert_eq!(next.output, [zembed::Output::Text(r#"["undefined",0]"#.into())]);
```

The second module emits `["undefined",0]`. It cannot read the first module’s `count`.

> **Ownership**
>
> A view can run fresh modules, call granted programs and narrow access further. Keep the owner for sessions, manual cells, restore and shutdown.
