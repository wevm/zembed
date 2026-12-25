# Sessions

A session keeps one JavaScript realm across turns, with its globals, closures and stored values.

```mermaid
sequenceDiagram
  participant App as Application
  participant Session as Session realm
  App->>Session: create with stored
  App->>Session: exec turn 1
  Session-->>App: result.stored
  App->>App: merge writes
  App->>Session: exec turn 2
  Session-->>App: result.stored
```

Each turn has its own output and fuel. A session runs one turn at a time, and a second turn fails with `busy` (`HostError.busy` in Swift). An uncaught exception fails the turn and leaves the realm usable.

**Example: carry a cart between turns.** The first turn creates a global cart, and the second adds to it.

```ts
// The second turn reads the cart the first turn built.
import { Runtime } from 'zembed'

await using runtime = await Runtime.create()
const session = runtime.js.session.create()

await session.exec(`globalThis.cart = ['tea']`) // [!code highlight]
// [!code highlight:3]
const receipt = await session.exec(
  `cart.push('jam'); text(cart.join(' + '))`,
)
console.log(receipt.output) // [{ text: 'tea + jam', type: 'text' }]
```

```zig
// The second turn reads the cart the first turn built.
var session = try runtime.js.session.create(.{});
defer session.deinit();

var first = try session.exec("globalThis.cart = ['tea']", .{}); // [!code highlight]
defer first.deinit();
// [!code highlight:4]
var receipt = try session.exec(
    "cart.push('jam'); text(cart.join(' + '))",
    .{},
);
defer receipt.deinit();

std.debug.print("{s}\n", .{receipt.output[0].text}); // tea + jam
```

```rust
// The second turn reads the cart the first turn built.
let mut session = runtime.js.new_session()?;

session.exec("globalThis.cart = ['tea']").await?; // [!code highlight]
// [!code highlight:3]
let receipt = session
    .exec("cart.push('jam'); text(cart.join(' + '))")
    .await?;

assert_eq!(
    receipt.output,
    [zembed::Output::Text("tea + jam".into())]
);
```

```swift
// The second turn reads the cart the first turn built.
let session = try runtime.js.session.create()

_ = try await session.exec("globalThis.cart = ['tea']") // [!code highlight]
// [!code highlight:2]
let receipt = try await session.exec(
  "cart.push('jam'); text(cart.join(' + '))")

precondition(receipt.output == [.text("tea + jam")])
```

The second turn emits `tea + jam`.

**Restore a snapshot after a hard stop.** A fuel stop or a cancellation leaves the session unavailable. `session.snapshot()` copies an idle realm, and `restore` resumes it.

**Example: restore a ticket counter.** The closure keeps its private counter across the snapshot.

```ts
// Snapshot a closure and its counter, then restore them.
import { Runtime } from 'zembed'

await using runtime = await Runtime.create()
const session = runtime.js.session.create()
await session.exec(
  'let last = 41; globalThis.nextTicket = () => ++last',
)
const snapshot = session.snapshot() // [!code highlight]
session.close()

const resumed = runtime.js.session.restore({ snapshot }) // [!code highlight]
const ticket = await resumed.exec('text(nextTicket())')
console.log(ticket.output) // [{ text: '42', type: 'text' }]
```

```zig
// Snapshot a closure and its counter, then restore them.
var bytes: std.Io.Writer.Allocating = .init(init.gpa);
defer bytes.deinit();
{
    var session = try runtime.js.session.create(.{});
    defer session.deinit();
    var first = try session.exec(
        "let last = 41; globalThis.nextTicket = () => ++last",
        .{},
    );
    defer first.deinit();
    try session.snapshot(&bytes.writer); // [!code highlight]
}

var resumed = try runtime.js.session.restore(bytes.written()); // [!code highlight]
defer resumed.deinit();
var ticket = try resumed.exec("text(nextTicket())", .{});
defer ticket.deinit();

std.debug.print("{s}\n", .{ticket.output[0].text}); // 42
```

```rust
// Snapshot a closure and its counter, then restore them.
let mut session = runtime.js.new_session()?;
session
    .exec("let last = 41; globalThis.nextTicket = () => ++last")
    .await?;
let bytes = session.snapshot()?; // [!code highlight]
drop(session);

let mut resumed = runtime.js.session().restore(&bytes)?; // [!code highlight]
let ticket = resumed.exec("text(nextTicket())").await?;

assert_eq!(ticket.output, [zembed::Output::Text("42".into())]);
```

```swift
// Snapshot a closure and its counter, then restore them.
let session = try runtime.js.session.create()
_ = try await session.exec(
  "let last = 41; globalThis.nextTicket = () => ++last")
let bytes = try session.snapshot() // [!code highlight]

let resumed = try runtime.js.session.restore(bytes) // [!code highlight]
let ticket = try await resumed.exec("text(nextTicket())")

precondition(ticket.output == [.text("42")])
```

The first restored turn emits ticket `42`.

**Stored values cross as JSON.** The guest reads with `load` and writes with `store`. `result.stored` holds only the turn's writes, so merge them into the application's copy.

**Example: count an invoice and merge the result.** The turn changes one of two seeded keys.

```ts
// Seed two keys, change one, and merge the turn's writes.
import { Runtime } from 'zembed'

await using runtime = await Runtime.create()
const saved = { currency: 'EUR', invoices: 41 }
const session = runtime.js.session.create({ stored: saved }) // [!code highlight]

const turn = await session.exec(
  `store('invoices', load('invoices') + 1)`,
)
console.log({ ...saved, ...turn.stored }) // [!code highlight]
// { currency: 'EUR', invoices: 42 }
```

```zig
// Seed two keys, change one, and read the turn's writes.
// [!code highlight:4]
var session = try runtime.js.session.create(.{ .stored = &.{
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
let mut session = runtime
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
var saved: [String: Json] = ["currency": "EUR", "invoices": 41]
// [!code highlight:2]
let session = try runtime.js.session.create(
  SessionOptions(stored: saved))

let turn = try await session.exec(
  "store('invoices', load('invoices') + 1)")

for field in turn.stored { saved[field.key] = field.value } // [!code highlight]
print(Json.object(saved)) // {"currency":"EUR","invoices":42}
```

The merged values hold `invoices: 42` and keep `currency: "EUR"`. Zig prints the single write, `invoices=42`.

> **Object identity**
>
> A snapshot keeps the whole realm, so two variables that refer to one object still share it after restore.
