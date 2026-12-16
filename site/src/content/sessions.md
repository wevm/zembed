# Sessions

A session keeps one JavaScript realm across turns, so a harness can build state step by step. Globals, closures and [stored values](#storage) persist from one turn to the next.

`sandbox.js.session.create(options?)` allocates the realm and runs nothing. `session.exec(source, options?)` drives one turn to the end, dispatches its tool calls and returns a [result](#errors). Each turn has its own output and its own fuel budget. `session.spawn` starts a [manual turn](#manual) instead.

**A session runs one turn at a time.** A second turn while one runs fails with `busy` in TypeScript and `SessionUnavailable` in Zig and Rust and `HostError.sessionUnavailable` in Swift. An uncaught guest exception fails the turn and leaves the realm usable.

**Restore a trusted checkpoint after a hard stop.** A fuel stop, a cancellation or an abandoned manual turn leaves the session unavailable. `session.snapshot()` copies the realm while it is idle, paused or waiting. `sandbox.js.session.restore({ snapshot })` resumes the copy in a new session.

After a restore, settle the restored turn through `session.current` before starting another one. An idle session has no current turn. Close each session with `session.close()`, which also clears its [listeners](#session-events).

**Example: carry a cart between turns.** The first turn creates a global cart, and the second turn adds to it.

```ts
// The second turn reads the cart the first turn built.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const session = sandbox.js.session.create()

await session.exec(`globalThis.cart = ['tea']`) // [!code highlight]
// [!code highlight:3]
const receipt = await session.exec(
  `cart.push('jam'); text(cart.join(' + '))`,
)
console.log(receipt.output) // [{ text: 'tea + jam', type: 'text' }]
```

```zig
// The second turn reads the cart the first turn built.
var session = try sandbox.js.session.create(.{});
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
let mut session = sandbox.js.new_session()?;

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
let session = try sandbox.js.session.create()

_ = try await session.exec("globalThis.cart = ['tea']") // [!code highlight]
// [!code highlight:2]
let receipt = try await session.exec(
  "cart.push('jam'); text(cart.join(' + '))")

precondition(receipt.output == [.text("tea + jam")])
```

The second turn finds the cart intact and emits `tea + jam`.

**Example: restore a ticket counter.** The closure keeps its private counter across the snapshot.

```ts
// Snapshot a closure and its counter, then restore them.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const session = sandbox.js.session.create()
await session.exec(
  'let last = 41; globalThis.nextTicket = () => ++last',
)
const snapshot = session.snapshot() // [!code highlight]
session.close()

const resumed = sandbox.js.session.restore({ snapshot }) // [!code highlight]
const ticket = await resumed.exec('text(nextTicket())')
console.log(ticket.output) // [{ text: '42', type: 'text' }]
```

```zig
// Snapshot a closure and its counter, then restore them.
var bytes: std.Io.Writer.Allocating = .init(init.gpa);
defer bytes.deinit();
{
    var session = try sandbox.js.session.create(.{});
    defer session.deinit();
    var first = try session.exec(
        "let last = 41; globalThis.nextTicket = () => ++last",
        .{},
    );
    defer first.deinit();
    try session.snapshot(&bytes.writer); // [!code highlight]
}

var resumed = try sandbox.js.session.restore(bytes.written()); // [!code highlight]
defer resumed.deinit();
var ticket = try resumed.exec("text(nextTicket())", .{});
defer ticket.deinit();

std.debug.print("{s}\n", .{ticket.output[0].text}); // 42
```

```rust
// Snapshot a closure and its counter, then restore them.
let mut session = sandbox.js.new_session()?;
session
    .exec("let last = 41; globalThis.nextTicket = () => ++last")
    .await?;
let bytes = session.snapshot()?; // [!code highlight]
drop(session);

let mut resumed = sandbox.js.session().restore(&bytes)?; // [!code highlight]
let ticket = resumed.exec("text(nextTicket())").await?;

assert_eq!(ticket.output, [zembed::Output::Text("42".into())]);
```

```swift
// Snapshot a closure and its counter, then restore them.
let session = try sandbox.js.session.create()
_ = try await session.exec(
  "let last = 41; globalThis.nextTicket = () => ++last")
let bytes = try session.snapshot() // [!code highlight]

let resumed = try sandbox.js.session.restore(bytes) // [!code highlight]
let ticket = try await resumed.exec("text(nextTicket())")

precondition(ticket.output == [.text("42")])
```

The restored closure still holds `last`, so the first restored turn emits ticket `42`.

> **Object identity**
>
> A snapshot keeps the whole realm, so two variables that refer to one object still share it after restore. Saving each variable as separate JSON would split them.
