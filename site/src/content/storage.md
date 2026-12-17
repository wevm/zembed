# Stored values

A harness can seed a session with JSON values and read back each turn's changes. The application keeps the authoritative copy and merges every turn's writes into it.

Pass the initial values as `stored` to `sandbox.js.session.create` or `sandbox.js.spawn`. The guest calls `load(key)` to read a copy and `store(key, value)` to record a change. `load` returns `undefined` for a missing key, and later turns read earlier writes.

`result.stored` holds only the current turn's writes, with the last value for each key. A key the turn left alone does not appear. Merge the writes into the application store instead of replacing it.

`storageBytes` sets the room for new writes, 1 MiB by default. A `store` past that room throws a `TypeError` in the guest.

**Example: count an invoice and merge the result.** The turn changes one of two seeded keys, so its writes name only that key.

```ts
// Seed two keys, change one, and merge the turn's writes.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const saved = { currency: 'EUR', invoices: 41 }
const session = sandbox.js.session.create({ stored: saved }) // [!code highlight]

const turn = await session.exec(
  `store('invoices', load('invoices') + 1)`,
)
console.log({ ...saved, ...turn.stored }) // [!code highlight]
// { currency: 'EUR', invoices: 42 }
```

```zig
// Seed two keys, change one, and read the turn's writes.
// [!code highlight:4]
var session = try sandbox.js.session.create(.{ .stored = &.{
    .{ .key = "currency", .value = "\"EUR\"" },
    .{ .key = "invoices", .value = "41" },
} });
defer session.deinit();

var turn = try session.exec(
    "store('invoices', load('invoices') + 1)",
    .{},
);
defer turn.deinit();

const write = turn.stored[0]; // [!code highlight]
std.debug.print("{s}={s}\n", .{ write.key, write.value });
// invoices=42
```

```rust
// Seed two keys, change one, and merge the turn's writes.
use zembed::{SessionOptions, Stored, json};
let mut saved: Stored = [
    ("currency".into(), json!("EUR")),
    ("invoices".into(), json!(41)),
]
.into_iter()
.collect();
// [!code highlight:4]
let mut session = sandbox
    .js
    .session()
    .create(SessionOptions::default().stored(saved.clone()))?;

let turn = session
    .exec("store('invoices', load('invoices') + 1)")
    .await?;

saved.extend(turn.stored); // [!code highlight]
println!("{}", json!(saved)); // {"currency":"EUR","invoices":42}
```

```swift
// Seed two keys, change one, and merge the turn's writes.
// Swift sessions take no stored seed yet, so a turn writes both.
let session = try sandbox.js.session.create()
let seed = try await session.exec(
  "store('currency', 'EUR'); store('invoices', 41)")
var saved = seed.stored

let turn = try await session.exec(
  "store('invoices', load('invoices') + 1)")

for field in turn.stored { saved[field.key] = field.value } // [!code highlight]
print(Json.object(saved)) // {"currency":"EUR","invoices":42}
```

The turn writes only `invoices`, so the merged values hold `invoices: 42` and keep `currency: "EUR"`. Zig prints that single write, `invoices=42`. Replacing the store with the turn's writes would lose `currency`.

> **Values and snapshots**
>
> Stored values cross the boundary as JSON. A [snapshot](#snapshots) keeps the whole realm, including values that JSON cannot hold.
