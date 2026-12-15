# Stored values

A harness can seed a session with JSON values and read back each turn's changes. The application keeps the authoritative copy and merges every turn's writes into it.

Pass the initial values as `stored` to `sandbox.js.session.create` or `sandbox.js.spawn`. The guest calls `load(key)` to read a copy and `store(key, value)` to record a change. `load` returns `undefined` for a missing key, and later turns read earlier writes.

`result.stored` holds only the current turn's writes, with the last value for each key. A key the turn left alone does not appear. Merge the writes into the application store instead of replacing it.

`storageBytes` sets the room for new writes, 1 MiB by default. A `store` past that room throws a `TypeError` in the guest.

**Example: increment a counter and merge the result.**

```ts
// Seed two keys, change one, and merge the turn's writes.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const saved = { count: 41, unit: 'files' }
const session = sandbox.js.session.create({ stored: saved })
try {
  const turn = await session.exec(`store('count', load('count') + 1)`)
  console.log(turn.stored, { ...saved, ...turn.stored })
} finally {
  session.close()
}
```

```zig
// Seed two keys, change one, and read the turn's writes.
var session = try sandbox.js.session.create(.{ .stored = &.{
    .{ .key = "count", .value = "41" },
    .{ .key = "unit", .value = "\"files\"" },
} });
defer session.deinit();
var turn = try session.exec("store('count', load('count') + 1)", .{});
defer turn.deinit();
std.debug.assert(turn.stored.len == 1);
std.debug.print("{s}={s}\n", .{ turn.stored[0].key, turn.stored[0].value });
```

```rust
// Seed two keys, change one, and merge the turn's writes.
use zembed::{SessionOptions, json};
let mut saved: zembed::Stored = [("count".into(), json!(41)), ("unit".into(), json!("files"))].into();
let mut session = sandbox.js.session().create(SessionOptions::default().stored(saved.clone()))?;
let turn = session.exec("store('count', load('count') + 1)").await?;
assert_eq!(turn.stored, [("count".into(), json!(42))].into());
saved.extend(turn.stored);
assert_eq!(saved, [("count".into(), json!(42)), ("unit".into(), json!("files"))].into());
```

The turn reports only `count: 42`. The merged store holds `count: 42` and `unit: "files"`. Replacing the store with `turn.stored` would lose `unit`.

> **Values and snapshots**
>
> Stored values cross the boundary as JSON. A [snapshot](#snapshots) keeps the whole realm, including values that JSON cannot hold.
