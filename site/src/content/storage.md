# Stored values

Seed a session with JSON values in `stored`. Guest code reads a copy with `load` and records a change with `store`. A missing key returns `undefined`.

`result.stored` contains only the last write to each key in the current turn. Merge these writes into the application store to retain untouched keys.

**Example: update a file count.**

```js
// Change one key and keep another untouched.
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

await using os = await Os.create({ programs: [javascript()] })
const session = os.js.session.create({
  stored: { count: 41, unit: 'files' },
})
try {
  const first = await session.exec({
    source: `store('count', load('count') + 1)`,
  })
  console.log(first.stored)
  const next = await session.exec({
    source: `text([load('count'), load('unit')])`,
  })
  console.log(next.output, next.stored)
} finally {
  session.close()
}
```

```zig
// Initial values are JSON bytes.
var session = try os.js.session.create(.{ .stored = &.{
    .{ .key = "count", .value = "41" },
    .{ .key = "unit", .value = "\"files\"" },
} });
defer session.deinit();
var first = try session.exec(.{ .source = "store('count', load('count') + 1)" });
defer first.deinit();
std.debug.assert(first.stored.len == 1);
var next = try session.exec(.{ .source = "text([load('count'), load('unit')])" });
defer next.deinit();
std.debug.print("{s}\n", .{next.output[0].text});
```

```rust
// Initial values form a map.
use zembed::{ExecOptions, SessionOptions, TurnOptions, json};
let mut session = os.js.session().create(SessionOptions {
    stored: [("count".into(), json!(41)), ("unit".into(), json!("files"))].into(),
    ..Default::default()
})?;
let first = session.exec(ExecOptions {
    spawn: TurnOptions {
        source: "store('count', load('count') + 1)", ..Default::default()
    }, ..Default::default()
}).await?;
assert_eq!(first.stored, [("count".into(), json!(42))].into());
let next = session.spawn(TurnOptions {
    source: "text([load('count'), load('unit')])", ..Default::default()
})?;
assert_eq!(next.state().events.len(), 1);
```

The first result contains only `count: 42`. The next turn emits `[42,"files"]` and reports no writes. Replacing everything with `first.stored` would lose `unit`.

> **Capacity**
>
> Set `storageBytes` at creation or on a standalone cell. The default reserves 1 MiB for writes. A [snapshot](#snapshots) also keeps the computation itself.
