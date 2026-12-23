# Manual cells

A manual cell runs until it needs an answer from the harness, then waits for it.

```mermaid
stateDiagram-v2
  [*] --> running : spawn
  running --> waiting
  running --> paused
  running --> ok
  running --> failed
  running --> limited
  waiting --> running : resolve / reject
  paused --> running : proceed
  ok --> [*] : close
  failed --> [*] : close
  limited --> [*] : close
```

`sandbox.js.spawn`, `sandbox.sh.spawn` and `sandbox.py.spawn` return a live cell at its first stop. `session.spawn` starts a manual turn in a [session](#sessions). `events` lists new effects since the last step, and `pending` lists outstanding calls in issue order. [Checkpoints](#snapshots) and [replay](#replay) build on this loop.

|Status|Next action|
|---|---|
|`waiting`|Answer a call in `pending`.|
|`paused`|A [slice](#slices) ended. Call `proceed()`.|
|`ok`|Read the final events and close the cell.|
|`failed`|Read `error.message` and close the cell.|
|`limited`|Read `limit` and close the cell.|

**Answer each pending ID once.** `resolve` fulfills a call with JSON, and `reject` throws an `Error` with the message in the guest. A second answer to the same ID fails with `unknown-call`. Close every manual cell, including after an error.

**Example: answer a price lookup by hand.** The guest asks `market.price` for `ACME`, and the host supplies the price.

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

```swift
// Read the pending call, then supply its answer.
let cell = try sandbox.js.spawn(
  "text(await tools.market.price('ACME') * 2)")
let id = cell.state.pending[0].id

let state = try cell.resolve(id, 21) // [!code highlight]
precondition(state.events == [.output(.text("42"))])
```

The guest doubles the answer and emits `42`. No registered handler runs, since `resolve` and `reject` run no tool.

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

```swift
// Reject the pending call with a message for the guest.
let cell = try sandbox.js.spawn(
  """
  try {
    await tools.customers.find('Ada')
  } catch (error) {
    text(error.message)
  }
  """)
let id = cell.state.pending[0].id

let state = try cell.reject(id, "CRM offline") // [!code highlight]
precondition(state.events == [.output(.text("CRM offline"))])
```

The guest emits `CRM offline` and ends with `ok`. An uncaught rejection fails the cell instead.

**A synchronous call waits like an asynchronous one.** A `sync` action that no handler supplies stops the cell inside the call. The answer returns from the call at the same point.

**Example: approve inside a synchronous call.** The guest reads `ledger.approve` without `await`, and the sandbox supplies only `ledger.total`.

```ts
// Answer the synchronous call the sandbox does not supply.
import { Sandbox } from 'zembed'
import { javascript, tool } from 'zembed/tools'

await using sandbox = await Sandbox.create({
  tools: [
    javascript({ lib: ['web'] }),
    tool({
      name: 'ledger',
      sync: true,
      actions: { total: () => 42 },
    }),
  ],
})
const cell = sandbox.js.spawn(`
  const approved = tools.ledger.approve('coffee')
  text(approved ? tools.ledger.total() : 0)
`)
const call = cell.state.pending[0]!

const state = cell.resolve({ id: call.id, value: true }) // [!code highlight]
console.log(state.events) // [{ type: 'text', text: '42' }]
cell.close()
```

```zig
// Answer the synchronous call the sandbox does not supply.
// Build with the web or node library.
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .tools = &.{sdk.tool(.{
        .name = "ledger",
        .sync = true,
        .actions = &.{.{ .name = "total", .run = total }},
    })},
});
defer sandbox.deinit();
var cell = try sandbox.js.spawn(
    \\const approved = tools.ledger.approve('coffee')
    \\text(approved ? tools.ledger.total() : 0)
, .{});
defer cell.deinit();
const call = cell.state().pending[0];
std.debug.print("{s}\n", .{call.tool}); // ledger.approve

try cell.resolve(.{ .id = call.id, .value = "true" }); // [!code highlight]
std.debug.print("{s}\n", .{cell.state().events[0].output.text}); // 42
```

```rust
// Answer the synchronous call the sandbox does not supply.
// Enable the web or node feature.
use zembed::{Event, Output};
let sandbox = Sandbox::with_tool(
    sandbox::tool("ledger")
        .sync_action("total", |(): ()| Ok(zembed::json!(42))),
)?;
let mut cell = sandbox.js.spawn(
    "
    const approved = tools.ledger.approve('coffee')
    text(approved ? tools.ledger.total() : 0)
    ",
)?;
let id = cell.state().pending[0].id();

let state = cell.resolve(id, true)?; // [!code highlight]
assert_eq!(
    state.events,
    [Event::Output(Output::Text("42".into()))]
);
```

```swift
// Answer the synchronous call the sandbox does not supply.
// Build with -Dlib=web or -Dlib=node.
let sandbox = try await Sandbox.with(
  tool("ledger").syncAction("total") { _ in .number(42) })
let cell = try sandbox.js.spawn(
  """
  const approved = tools.ledger.approve('coffee')
  text(approved ? tools.ledger.total() : 0)
  """)
let id = cell.state.pending[0].id

let state = try cell.resolve(id, true) // [!code highlight]
precondition(state.events == [.output(.text("42"))])
```

The harness approves, and the guest emits `42` from the supplied `total`.

**`for await` runs the sandbox's own tools.** It returns only the harness's calls. The loop proceeds through pauses, runs registered actions and file calls, and fires timers. A pass that answers nothing fails with `unanswered`. After the loop, `cell.result` holds what `exec` returns.

**Example: run the weather tool, ask the harness to approve.** The loop runs `weather`, so only `approve` reaches the harness.

```ts
// Answer only the calls the sandbox cannot.
import { Sandbox } from 'zembed'
import { tool } from 'zembed/tools'

await using sandbox = await Sandbox.create({
  tools: [
    tool({ name: 'weather', actions: { today: () => 'sunny' } }),
  ],
})
const cell = sandbox.js.spawn(`
  const sky = await tools.weather.today()
  const ok = await tools.approve({ plan: 'picnic', sky })
  text(ok ? 'picnic is on' : 'stay in')`)

// [!code highlight:4]
for await (const state of cell) {
  for (const call of state.pending)
    cell.resolve({ id: call.id, value: true })
}
console.log(cell.result)
// { output: [{ text: 'picnic is on', type: 'text' }], status: 'ok', stored: {} }
```

```zig
// Answer only the calls the sandbox cannot.
var cell = try sandbox.js.spawn(
    \\const sky = await tools.weather.today()
    \\const ok = await tools.approve({ plan: 'picnic', sky })
    \\text(ok ? 'picnic is on' : 'stay in')
, .{});
defer cell.deinit();
// [!code highlight:3]
while (try cell.next()) |state| {
    for (state.pending) |call| try cell.resolve(.{ .id = call.id, .value = "true" });
}
var run = try cell.result(null);
defer run.deinit();
// picnic is on
```

```rust
// Answer only the calls the sandbox cannot.
let mut cell = sandbox.js.spawn(
    "const sky = await tools.weather.today()
     const ok = await tools.approve({ plan: 'picnic', sky })
     text(ok ? 'picnic is on' : 'stay in')",
)?;
// [!code highlight:7]
while let Some(state) = cell.next().await? {
    let ids: Vec<u32> =
        state.pending.iter().map(|call| call.id()).collect();
    for id in ids {
        cell.resolve(id, true)?;
    }
}
let run = cell.result().ok_or("no result")??;
// [Text("picnic is on")]
```

```swift
// Answer only the calls the sandbox cannot.
let cell = try sandbox.js.spawn(
  """
  const sky = await tools.weather.today()
  const ok = await tools.approve({ plan: 'picnic', sky })
  text(ok ? 'picnic is on' : 'stay in')
  """)
// [!code highlight:5]
while let state = try await cell.next() {
  for call in state.pending {
    try cell.resolve(call.id, true)
  }
}
let run = try cell.result()!.get()
precondition(run.output == [.text("picnic is on")])
```

Each program prints `picnic is on` after one pass.

**Pass `timers: 'manual'` to own time.** Each timer then stays in `pending` until the harness fires it with `resolve({ id })`. The default `auto` fires timers inside the loop.

> **Arguments**
>
> A call with no argument has a `null` input and sets `omitted`. A call with an explicit `null` has the same input without that flag.
