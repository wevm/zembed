# Manual cells

A manual cell stops at each tool call and lets the harness settle it by hand. A harness uses one to approve calls, route them elsewhere or save a [snapshot](#snapshots) before answering.

`sandbox.js.spawn(source, options?)` starts a standalone cell. `session.spawn(source, options?)` starts a manual turn in a [session](#sessions). Both run until the first stop and return a live cell synchronously.

**A manual cell runs no tool automatically.** The guest's `tools` proxy turns each call into a pending request, even for a registered tool. `tools.market.price(input)` creates a call named `market.price`.

Inspect `cell.state` after every step. `events` lists the new effects since the last step. `pending` lists every call still outstanding, so an older call can stay pending without a new event.

|Status|Meaning|Next action|
|---|---|---|
|`waiting`|The guest awaits a call in `pending`.|Call `resolve` or `reject` for one call, or take a snapshot.|
|`paused`|A [slice](#slices) ended. A pause carries no events.|Call `proceed()`, or take a snapshot.|
|`ok`|The module finished.|Read the final events and close the cell.|
|`failed`|The guest threw or failed to parse.|Read `error.message` and close the cell.|
|`limited`|The cell reached its fuel or heap ceiling.|Read `limit` and close the cell.|

**Answer each pending ID once.** `resolve({ id, value })` fulfills a call with JSON, and `reject({ id, message })` throws an `Error` with that message in the guest. A second answer to the same ID fails with `unknown-call`, `error.UnknownCall` or `Error::UnknownCall`. Close every manual cell, including after an error.

**Example: answer a price lookup by hand.** The guest asks `market.price` for `ACME`, and the host supplies the price itself.

```ts
// Read the pending call, then supply its answer.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const cell = sandbox.js.spawn(
  `text(await tools.market.price('ACME') * 2)`,
)
const call = cell.state.pending[0]!

const state = cell.resolve({ id: call.id, value: 21 }) // [!code highlight]
console.log(state.status, state.events)
// ok [{ text: '42', type: 'text' }]
cell.close()
```

```zig
// Read the pending call, then supply its answer.
var cell = try sandbox.js.spawn(
    "text(await tools.market.price('ACME') * 2)",
    .{},
);
defer cell.deinit();
const call = cell.state().pending[0];

try cell.resolve(.{ .id = call.id, .value = "21" }); // [!code highlight]
std.debug.print("{s}\n", .{cell.state().events[0].output.text});
// 42
```

```rust
// Read the pending call, then supply its answer.
use zembed::{Event, Output};
let mut cell = sandbox
    .js
    .spawn("text(await tools.market.price('ACME') * 2)")?;
let id = cell.state().pending[0].id();

let state = cell.resolve(id, 21)?; // [!code highlight]
assert_eq!(
    state.events,
    [Event::Output(Output::Text("42".into()))]
);
```

The guest doubles the answer and emits `42`. No registered handler ran.

**Example: refuse a lookup.** The guest catches the rejection like any rejected promise.

```ts
// Reject the pending call with a message for the guest.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const cell = sandbox.js.spawn(`
  try {
    await tools.customers.find('Ada')
  } catch (error) {
    text(error.message)
  }
`)
const call = cell.state.pending[0]!

const state = cell.reject({ id: call.id, message: 'CRM offline' }) // [!code highlight]
console.log(state.status, state.events)
// ok [{ text: 'CRM offline', type: 'text' }]
cell.close()
```

```zig
// Reject the pending call with a message for the guest.
var cell = try sandbox.js.spawn(
    \\try {
    \\  await tools.customers.find('Ada')
    \\} catch (error) {
    \\  text(error.message)
    \\}
, .{});
defer cell.deinit();
const call = cell.state().pending[0];

try cell.reject(.{ .id = call.id, .message = "CRM offline" }); // [!code highlight]
std.debug.print("{s}\n", .{cell.state().events[0].output.text});
// CRM offline
```

```rust
// Reject the pending call with a message for the guest.
use zembed::{Event, Output};
let mut cell = sandbox.js.spawn(
    "
    try {
      await tools.customers.find('Ada')
    } catch (error) {
      text(error.message)
    }
    ",
)?;
let id = cell.state().pending[0].id();

let state = cell.reject(id, "CRM offline")?; // [!code highlight]
assert_eq!(
    state.events,
    [Event::Output(Output::Text("CRM offline".into()))]
);
```

The guest catches the error, emits `CRM offline` and ends with `ok`. An uncaught rejection fails the cell instead.

> **Arguments**
>
> A call with no argument has a `null` input and sets `omitted`. A call with an explicit `null` has the same input without that flag.
