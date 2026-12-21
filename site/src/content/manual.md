# Manual cells

A manual cell runs until it needs an answer from the harness. JavaScript, shell and Python share one loop for approvals, checkpoints and recovery.

`sandbox.js.spawn`, `sandbox.sh.spawn` and `sandbox.py.spawn` take source and optional inputs. Each returns a live cell at its first stop. `session.spawn` starts a manual JavaScript turn in a [session](#sessions).

**`resolve` and `reject` run no tool automatically.** The guest's `tools` proxy turns each call into a pending request, even for a registered tool. `tools.market.price(input)` creates a call named `market.price`. To let the sandbox answer its own tools, drive the cell with [`for await`](#manual).

`events` lists new effects since the last step. `pending` lists all outstanding calls in issue order. The guest receives answers in delivery order, which decides the winner of `Promise.race`.

For wide batches, collect new calls from `events`. Read `pending` after a restore or when the host needs the full list. A full list after each answer costs quadratic work across the batch.

In Zig, `cell.state()` requests the full list. For incremental reads, start each cell with a null `?Cell.Cursor` and call `cell.delta(&cursor, &removed)` after each step. A null `removed` replaces the list. Otherwise retire those slots without shifting and append `pending`.

|Status|Meaning|Next action|
|---|---|---|
|`waiting`|The guest awaits a call in `pending`.|Answer a call, or save a checkpoint after `next()` yields.|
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

```swift
// Read the pending call, then supply its answer.
let cell = try sandbox.js.spawn(
  "text(await tools.market.price('ACME') * 2)")
let id = cell.state.pending[0].id

let state = try cell.resolve(id, 21) // [!code highlight]
precondition(state.events == [.output(.text("42"))])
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

The guest catches the error, emits `CRM offline` and ends with `ok`. An uncaught rejection fails the cell instead.

**A synchronous call waits like an asynchronous one.** A `sync` tool action that no handler supplies, or a Node `readFileSync` on a backend that answers later, stops the cell inside the call. The call joins `pending` with its operation ID, so the harness journals it before any effect. Its answer returns from the call at the same point, and a checkpoint at that stop resumes there. `exec` denies an unsupplied synchronous action, as it denies an unknown asynchronous one, and `next()` settles a backend's `fs.load` itself.

**Example: approve inside a synchronous call.** The guest reads `ledger.approve` without `await`. The sandbox supplies only `ledger.total`, so the harness answers the approval.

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

**`for await` runs the sandbox's own tools and returns only the harness's calls.** The loop proceeds through pauses, runs each registered action, file call and nested `tools.js.exec`, and fires timers. It stops only when every pending call belongs to the harness. Each step is a call to `next()`: TypeScript, Rust and Swift await `cell.next()`, and Zig calls it in a `while` loop. TypeScript's `for await` calls it for each pass.

**Save a checkpoint at a wait from the loop.** The sandbox finishes its own calls before it yields. A raw `snapshot()` copies the VM alone. `checkpoint()` also keeps the result so far, remaining budgets, timer policy and unread answers.

**Answer at least one call in each pass.** A pass that answers nothing fails with `unanswered`, `error.Unanswered` or `Error::Unanswered`, and closes the cell. Leaving the loop early also closes it. Once the loop ends, `cell.result` holds the status and output that `exec` returns. Rust and Swift read it with `cell.result()`, and every read returns it again. Zig takes it once with `cell.result(diagnostics)`.

**Example: run the weather tool, ask the harness to approve.** The sandbox supplies `weather`, so the loop runs it. Only `approve` reaches the harness.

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

Each program prints `picnic is on` after one pass. The [TypeScript](https://github.com/wevm/zembed/blob/main/bindings/ts/examples/loop.ts), [Zig](https://github.com/wevm/zembed/blob/main/examples/loop.zig), [Rust](https://github.com/wevm/zembed/blob/main/bindings/rust/examples/loop.rs) and [Swift](https://github.com/wevm/zembed/blob/main/bindings/swift/Examples/Loop/main.swift) examples run it.

**Resume an order when its freight quote arrives.** The checkpoint keeps the subtotal and the unanswered request together.

```ts
// Save the order before requesting freight.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
using order = sandbox.js.spawn(`
  const subtotal = 48
  return subtotal + await tools.freight('Lisbon')`)

const { id } = (await order.next())!.pending[0]!
const checkpoint = await order.checkpoint() // [!code highlight]

// [!code highlight:4]
using resumed = sandbox.js.restore({
  checkpoint,
  replies: [{ id, value: 7 }],
})
await resumed.next()

const result = resumed.result
if (result?.status === 'ok') console.log(result.value) // 55
```

```zig
// Save the order before requesting freight.
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{});
defer sandbox.deinit();
const id, const checkpoint = save: {
    var order = try sandbox.js.spawn(
        \\const subtotal = 48
        \\return subtotal + await tools.freight('Lisbon')
    , .{});
    defer order.deinit();
    const wait = (try order.next()).?;
    break :save .{ wait.pending[0].id, try order.checkpoint() }; // [!code highlight]
};
defer init.gpa.free(checkpoint);

// [!code highlight:3]
var resumed = try sandbox.js.restoreCheckpoint(checkpoint, &.{
    .{ .resolve = .{ .id = id, .value = "7" } },
});
defer resumed.deinit();
_ = try resumed.next();

var result = try resumed.result(null);
defer result.deinit();
try std.testing.expectEqualStrings("55", result.value.?);
```

```rust
// Save the order before requesting freight.
use zembed::{Reply, Sandbox, json};

let sandbox = Sandbox::new()?;
let (id, checkpoint) = {
    let mut order = sandbox.js.spawn(
        "const subtotal = 48
         return subtotal + await tools.freight('Lisbon')",
    )?;
    let wait = order.next().await?.ok_or("missing wait")?;
    let id = wait.pending.first().ok_or("missing quote")?.id();
    (id, order.checkpoint()?) // [!code highlight]
};

// [!code highlight:8]
let mut resumed = sandbox.js.restore_checkpoint(
    &checkpoint,
    &[Reply::Resolve {
        id,
        value: json!(7),
        now: None,
    }],
)?;
resumed.next().await?;

let result = resumed.result().ok_or("missing order")??;
assert_eq!(result.value, Some(json!(55)));
```

```swift
// Save the order before requesting freight.
import Zembed

let sandbox = try await Sandbox.create()
let id: UInt32
let checkpoint: [UInt8]
do {
  let order = try sandbox.js.spawn("""
    const subtotal = 48
    return subtotal + await tools.freight('Lisbon')
    """)
  id = try await order.next()!.pending[0].id
  checkpoint = try order.checkpoint() // [!code highlight]
}

// [!code highlight:3]
let resumed = try sandbox.js.restore(
  checkpoint: checkpoint, replies: [.resolve(id, 7)]
)
_ = try await resumed.next()

let result = try resumed.result()!.get()
precondition(result.value == 55)
```

The first `next()` delivers the quote, and the order totals `55`. Without replies, `next()` returns the original calls without repeating earlier events.

**Keep delivery order.** Restore checks every reply against the saved wait before installing files or running the guest. A duplicate or unknown ID fails with `unknown-call`. A partial list leaves the other calls open. An earlier reply can win `Promise.race` even with a higher ID.

**Keep the checkpoint with the Brain.** Authenticate the bytes against the tenant and run. The checksum detects damage only. Send a Hand the authorized request and operation ID. Record each reply before settlement, in delivery order. If a send has no known outcome, reconcile it before another send.

**Restore into a fresh sandbox.** Without a store, a checkpoint includes the private files and edits over pinned read-only mounts. Create the same tools, grants and mounts without seed files. Restore refuses a different live workspace, mount version or tool declaration with `stale-snapshot`.

With a store, first restore the sandbox. The checkpoint names its committed roots. A later write can invalidate the wait. Restore never rolls back a committed file. See [recovery](#recovery) for the two commit models.

**Check the stop before saving.** Capture outside a yielded wait fails with `not-paused`. Outstanding work returns `busy`. Sessions, writable backends and unversioned mounts cannot checkpoint. The record must fit in 8 MiB. Damaged bytes return `invalid-snapshot`.

**Quote a parcel without sharing the order.** The shell starts Python, and the harness sees only the freight request for Lisbon.

```ts
// Quote the destination without passing the carrier the order.
import { Sandbox } from 'zembed'
import { python, sh } from 'zembed/tools'

await using sandbox = await Sandbox.create({
  tools: [sh(), python()],
})
using order = sandbox.sh.spawn(`
  python -c 'print(48 + int(tools.freight("Lisbon")))'`)

for await (const state of order) {
  const call = state.pending[0]!
  if (
    call.type === 'tool' &&
    call.name === 'freight' &&
    call.input === 'Lisbon'
  )
    order.resolve({ id: call.id, value: '7' }) // [!code highlight]
  else order.reject({ id: call.id, message: 'No quote' })
}

console.log(order.result?.value?.stdout.trim()) // 55
```

```zig
// Quote the destination without passing the carrier the order.
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .tools = &.{ sdk.sh(), sdk.python() },
});
defer sandbox.deinit();
var order = try sandbox.sh.spawn(
    \\python -c 'print(48 + int(tools.freight("Lisbon")))'
, .{});
defer order.deinit();

while (try order.next()) |state| {
    const call = state.pending[0];
    if (std.mem.eql(u8, call.tool, "freight") and
        std.mem.eql(u8, call.input, "\"Lisbon\""))
    {
        try order.resolve(.{ .id = call.id, .value = "\"7\"" }); // [!code highlight]
    } else try order.reject(.{ .id = call.id, .message = "No quote" });
}

var result = try order.result(null);
defer result.deinit();
try std.testing.expectEqualStrings(
    \\{"exitCode":0,"stderr":"","stdout":"55\n"}
, result.value.?);
```

```rust
// Quote the destination without passing the carrier the order.
use zembed::{Call, Sandbox, sandbox};

let sandbox = Sandbox::create(
    sandbox::Create::default()
        .tools(vec![sandbox::sh(), sandbox::python()]),
)?;
let mut order = sandbox.sh.spawn(
    r#"python -c 'print(48 + int(tools.freight("Lisbon")))'"#,
)?;

while let Some(state) = order.next().await? {
    let call = state.pending.first().ok_or("missing quote")?;
    let id = call.id();
    if matches!(call, Call::Tool { tool, input, .. }
        if tool == "freight" && input == "Lisbon")
    {
        order.resolve(id, "7")?; // [!code highlight]
    } else {
        order.reject(id, "No quote")?;
    }
}

let result = order.result().ok_or("missing order")??;
assert_eq!(
    result.value.as_ref().and_then(|v| v.get("stdout")),
    Some(&zembed::json!("55\n"))
);
```

```swift
// Quote the destination without passing the carrier the order.
import Zembed

let sandbox = try await Sandbox.create(Create(tools: [sh(), python()]))
let order = try sandbox.sh.spawn("""
  python -c 'print(48 + int(tools.freight("Lisbon")))'
  """)

while let state = try await order.next() {
  let call = state.pending[0]
  if case .tool(let id, "freight", .string("Lisbon"), _) = call {
    try order.resolve(id, "7") // [!code highlight]
  } else {
    try order.reject(call.id, "No quote")
  }
}

let result = try order.result()!.get()
precondition(result.value?["stdout"] == "55\n")
```

Python adds the quote to the subtotal and the shell prints `55`.

**Save the outer cell.** A JavaScript child can call `tools.sh.exec(source)` and wait for a Python tool inside a pipeline. The outer `next()` returns the tool request. Restore the outer JavaScript cell, even when Python owns the request.

The checkpoint keeps each JavaScript realm, its output and its remaining fuel. Siblings can use the same local call ID. Answer only the distinct IDs in the outer `pending` list, in delivery order. Partial replies leave the other IDs intact.

Shell and Python rebuild local variables from the start of the script on each live answer. They reuse earlier file observations and replies without repeating writes or calls. A restore consumes its recorded answers in one pass, so 256 answers resume in about 22 ms.

**Exchange edits at a live wait.** On a [read-only mount](#backends), the Brain can select files from `sandbox.fs.changes('/repo')` for a Hand. Keep that record as the Hand's base. Apply the Hand's reply with `sandbox.fs.apply('/repo', edits, { base })` before answering the call. The next command reads the edits.

`apply` changes every file or none. A Brain edit made after the base stays. A path both sides changed returns `conflict` and leaves the sandbox as it was. After restore, apply edits before the first reply. A script waits on an unloaded file of a lazy mount, and its answers record the read. Manual scripts refuse a store or a writable backend.

**Pass `timers: 'manual'` to own time.** Each timer then stays in `pending` for the harness to fire with `resolve({ id })`. Zig passes `.timers = .manual`, Rust `SpawnOptions::default().timers(Timers::Manual)` and Swift `SpawnOptions(timers: .manual)`. The default `auto` fires timers inside the loop.

**A deterministic cell runs the same way every time it gets the same answers.** Pass `deterministic: { seed, startedAt }` to `spawn`. `Math.random()` and `crypto` then draw from `seed`. `Date` and `performance.now()` read the sandbox's clock in whole milliseconds, and the cell records each reading in its answers. The clock never reads earlier than `startedAt`, an answer's `now` or an earlier reading. `performance.now()` counts from `startedAt`, and the sandbox's `random` source no longer applies.

**Pass `now` with each answer.** `resolve({ id, value, now })` and `reject({ id, message, now })` raise the clock to `now` before the guest reads the answer. The clock never runs backwards, so an earlier `now` keeps the current time. A cell without the mode ignores `now`. Rust passes it as the last argument of `resolve_at` and `reject_at`, and Swift as `now:` on `resolve` and `reject`.

A snapshot keeps the clock and the generator, so a restored cell continues the same sequence. The seed must be nonzero, and `startedAt` must be a finite number of milliseconds since the Unix epoch. Otherwise `spawn` fails with `invalid-limit`, `error.Limit` or `Error::Limit`.

**Example: replay a release note.** The note's id comes from the seed and its time from the clock. The first run records both in its answers, so the replay publishes the same note.

```ts
// Replay a seeded cell and publish the same note.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()

const source = `
  const id = Math.random().toString(36).slice(2, 8)
  const version = await tools.version()
  await tools.publish(\`\${version} \${id} \${new Date().toISOString()}\`)`
const deterministic = { seed: 7, startedAt: Date.UTC(2026, 11, 15) } // [!code highlight]

const first = sandbox.js.spawn(source, {
  deterministic,
  id: 'release-1',
})
const { pending } = first.resolve({ id: 1, value: '1.4.0' })
const note = pending.find((call) => call.type === 'tool')?.input
const answers = first.takeAnswers()
first.close()

const again = sandbox.js.spawn(source, {
  answers,
  deterministic,
  id: 'release-1',
})
console.log(String(note).slice(0, 12)) // 1.4.0 tj1ffa
const replayed = again.state.pending.find(
  (call) => call.type === 'tool',
)
console.log(replayed?.input === note) // true
```

```zig
// Replay a seeded cell and publish the same note.
// [!code highlight:1]
const seeded: sdk.Deterministic = .{ .seed = 7, .started_at = 1797292800000 };

var first = try sandbox.js.spawn(source, .{ .deterministic = seeded, .id = "release-1" });
defer first.deinit();
try first.resolve(.{ .id = 1, .value = "\"1.4.0\"" });
const note = first.state().pending[0].input;
var answers = first.takeAnswers();
defer answers.deinit();

var again = try sandbox.js.spawn(source, .{ .deterministic = seeded, .answers = answers.items, .id = "release-1" });
defer again.deinit();
// again.state().pending[0].input equals note: "1.4.0 tj1ffa ..."
```

```rust
// Replay a seeded cell and publish the same note.
// [!code highlight:5]
let seeded = || {
    SpawnOptions::default()
        .deterministic(7, 1_797_292_800_000.0)
        .id("release-1")
};

let mut first = sandbox.js.spawn_with(SOURCE, seeded())?;
let state = first.resolve(1, json!("1.4.0"))?;
let note = waiting(&state.pending)?;
let answers = first.take_answers();

let again =
    sandbox.js.spawn_with(SOURCE, seeded().answers(answers))?;
assert_eq!(waiting(&again.state().pending)?, note);
// "1.4.0 tj1ffa ..."
```

```swift
// Replay a seeded cell and publish the same note.
let seeded = Deterministic(seed: 7, startedAt: 1_797_292_800_000) // [!code highlight]

let first = try sandbox.js.spawn(
  source, SpawnOptions(deterministic: seeded, id: "release-1"))
let note = try first.resolve(1, "1.4.0").pending.first
let answers = try first.takeAnswers()

let again = try sandbox.js.spawn(
  source,
  SpawnOptions(
    deterministic: seeded, answers: answers, id: "release-1"))
precondition(again.state.pending.first == note)
// 1.4.0 tj1ffa ...
```

Each program checks that the replay publishes the same note and prints `1.4.0 tj1ffa`. A different seed draws a different id. The [TypeScript](https://github.com/wevm/zembed/blob/main/bindings/ts/examples/deterministic.ts), [Zig](https://github.com/wevm/zembed/blob/main/examples/deterministic.zig), [Rust](https://github.com/wevm/zembed/blob/main/bindings/rust/examples/deterministic.rs) and [Swift](https://github.com/wevm/zembed/blob/main/bindings/swift/Examples/Deterministic/main.swift) examples run it.

**Rebuild a deterministic cell from its answers.** `cell.takeAnswers()` returns each call the cell settled since the last take, with its value or message and `now`. The loop's answers to supplied tools count too. Store them as JSON, and pass them to `spawn` as `answers` with the same source, seed and `id`. The new cell settles them in order and stops where the first run waited. As after a restore, that stop reports the values the cell holds as store events and no other events. Zig takes them as `.answers` from `Cell.takeAnswers`, Rust as `SpawnOptions::answers` and Swift as `SpawnOptions(answers:)`.

A replay checks each call the run makes against the stored answer. A different name or input, a missing call, or a run that ends first fails with `diverged`, `error.Diverged` or `Error::Diverged`. No tool or timer runs during the replay. Answers without `deterministic` fail with `invalid-limit`. Answers without `id` fail with `diverged`, since the replay must issue the first run's operation IDs.

**Replay a tape recorded without an `id`.** That run took 16 random hex digits. A journaled operation ID starts with them, up to its first `/`, so pass that text as `id`. A tape older than operation IDs has no such record, and no Hand holds a receipt under its ID. Store a new `id` with the tape and pass it to every replay.

A [sync tool](#custom-tools) call records an answer with `sync: true`, in order with the others. Its call has id 0 and the name `tool.action`, and a failure records the message `Tool failed`. A replay returns the stored reply without running the tool.

Node file calls record `fs.sync` answers. Replay returns the original file data and skips writes. Protect the answers like the files. Crypto bytes draw from the seed.

A completed `tools.js.exec` contributes its result to the parent's answers. Keep the `js.leaf` entries with it. They reserve the child's call IDs so later requests retain their original IDs.

Save the outer checkpoint while a JavaScript child waits. Replay rejects a `js.leaf` entry without its child's result as `diverged`.

With a TypeScript store, `next()` waits for synchronous file writes to commit. Until then, `state`, `snapshot()`, `takeAnswers()` and reads of the report from `resolve`, `reject` or `proceed` throw `busy`.

If publication fails, `next()` throws before it runs another tool or returns success. `cell.result` stays `undefined`. If the host skips `next()`, `sandbox.close()` reports the deferred failure.

**Clock reads record answers too.** The `Date` and `performance.now()` reads between two other answers form one answer with the call `{ type: 'clock' }`. Its value lists `[milliseconds, count]` readings: a reading of the sandbox's clock and the number of reads in a row that returned it. A replay returns the readings to the same reads in order. A read at another point, or another number of reads, fails with `diverged`.

**A busy loop adds about one reading per millisecond.** Reads within one millisecond share a reading, so `while (Date.now() - t < 1500) {}` adds about 1,500 readings, or 30 KB of JSON, however often it reads. Take the answers at each wait to keep each batch small, and bound a run with `maxChecks`.

**Example: resume after a restart.** The first process answers `version` and stores the answers. The next process replays them and waits on `approve` again.

```ts
// Replay stored answers in a new cell.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()

const source = `
  const id = Math.random().toString(36).slice(2, 8)
  const version = await tools.version()
  const ok = await tools.approve(version)
  text(ok ? \`ship \${version} \${id}\` : 'hold')`
const deterministic = { seed: 7, startedAt: Date.UTC(2026, 11, 15) }

const first = sandbox.js.spawn(source, {
  deterministic,
  id: 'release-1',
})
first.resolve({ id: 1, value: '1.4.0' })
const stored = JSON.stringify(first.takeAnswers()) // [!code highlight]
first.close()

const cell = sandbox.js.spawn(source, {
  answers: JSON.parse(stored), // [!code highlight]
  deterministic,
  id: 'release-1',
})
console.log(cell.resolve({ id: 2, value: true }).events)
// [{ text: 'ship 1.4.0 tj1ffa', type: 'text' }]
```

```zig
// Replay stored answers in a new cell.
var first = try sandbox.js.spawn(source, .{ .deterministic = seeded, .id = "release-1" });
try first.resolve(.{ .id = 1, .value = "\"1.4.0\"" });
var answers = first.takeAnswers(); // [!code highlight]
defer answers.deinit();
first.deinit();

var cell = try sandbox.js.spawn(source, .{ .deterministic = seeded, .answers = answers.items, .id = "release-1" }); // [!code highlight]
defer cell.deinit();
try cell.resolve(.{ .id = cell.state().pending[0].id, .value = "true" });
// ship 1.4.0 tj1ffa
```

```rust
// Replay stored answers in a new cell.
let mut first = sandbox.js.spawn_with(SOURCE, seeded())?;
first.resolve(1, json!("1.4.0"))?;
let stored = serde_json::to_string(&first.take_answers())?; // [!code highlight]
drop(first);

let answers: Vec<Answer> = serde_json::from_str(&stored)?;
let mut cell =
    sandbox.js.spawn_with(SOURCE, seeded().answers(answers))?; // [!code highlight]
let state = cell.resolve(2, true)?;
// [Output(Text("ship 1.4.0 tj1ffa"))]
```

```swift
// Replay stored answers in a new cell.
let first = try sandbox.js.spawn(
  source, SpawnOptions(deterministic: seeded, id: "release-1"))
try first.resolve(1, "1.4.0")
let stored = try Json.array(first.takeAnswers().map(\.json)).text // [!code highlight]

let answers = try (Json(parsing: stored)?.array ?? [])
  .map(Answer.init(json:))
// [!code highlight:4]
let cell = try sandbox.js.spawn(
  source,
  SpawnOptions(
    deterministic: seeded, answers: answers, id: "release-1"))
let state = try cell.resolve(2, true)
precondition(state.events == [.output(.text("ship 1.4.0 tj1ffa"))])
```

Each program prints `ship 1.4.0 tj1ffa`. The [TypeScript](https://github.com/wevm/zembed/blob/main/bindings/ts/examples/replay.ts), [Zig](https://github.com/wevm/zembed/blob/main/examples/replay.zig), [Rust](https://github.com/wevm/zembed/blob/main/bindings/rust/examples/replay.rs) and [Swift](https://github.com/wevm/zembed/blob/main/bindings/swift/Examples/Replay/main.swift) examples run it. The TypeScript, Rust and Swift JSON forms match, so answers move between them.

> **Arguments**
>
> A call with no argument has a `null` input and sets `omitted`. A call with an explicit `null` has the same input without that flag.
