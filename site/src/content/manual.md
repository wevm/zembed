# Manual cells

A manual cell stops at each tool call and lets the harness settle it by hand. A harness uses one to approve calls, route them elsewhere or save a [snapshot](#snapshots) before answering. [Exec and spawn](#exec-spawn) compares it with `exec`.

`sandbox.js.spawn(source, options?)` starts a standalone cell. `session.spawn(source, options?)` starts a manual turn in a [session](#sessions). Both run until the first stop and return a live cell synchronously.

**`resolve` and `reject` run no tool automatically.** The guest's `tools` proxy turns each call into a pending request, even for a registered tool. `tools.market.price(input)` creates a call named `market.price`. To let the sandbox answer its own tools, drive the cell with [`for await`](#manual).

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

**`for await` runs the sandbox's own tools and returns only the harness's calls.** The loop proceeds through pauses, runs each registered action, file call and nested `tools.js.exec`, and fires timers. It stops only when every pending call belongs to the harness. Zig calls `cell.next()` in a `while` loop, and Rust and Swift await `cell.next()`.

**A snapshot in the loop body is always clean.** Supplied calls run only inside the loop, never between passes, so a checkpoint holds no half-done tool. A snapshot taken while a supplied call runs throws `busy`. Zig and Rust return only after the work settles, so their snapshots cannot see it.

**Answer at least one call in each pass.** A pass that answers nothing fails with `unanswered`, `error.Unanswered` or `Error::Unanswered`, and closes the cell. Leaving the loop early also closes it. Once the loop ends, `cell.result` holds the status and output that `exec` returns. Zig reads it with `cell.result(diagnostics)`, and Rust and Swift with `cell.result()`.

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

**Pass `timers: 'manual'` to own time.** Each timer then stays in `pending` for the harness to fire with `resolve({ id })`. Zig passes `.timers = .manual`, Rust `SpawnOptions::default().timers(Timers::Manual)` and Swift `SpawnOptions(timers: .manual)`. The default `auto` fires timers inside the loop.

**A deterministic cell runs the same way every time it gets the same answers.** Pass `deterministic: { seed, startedAt }` to `spawn`. `Math.random()` and `crypto` then draw from `seed`, and `Date` reads `startedAt` until an answer moves it. `performance.now()` counts from `startedAt`. The sandbox's `clock` and `random` sources no longer apply.

**Pass `now` with each answer.** `resolve({ id, value, now })` and `reject({ id, message, now })` move the clock to `now` before the guest reads the answer. The clock never runs backwards, so an earlier `now` keeps the current time. A cell without the mode ignores `now`. Rust passes it as the last argument of `resolve_at` and `reject_at`, and Swift as `now:` on `resolve` and `reject`.

A snapshot keeps the clock and the generator, so a restored cell continues the same sequence. The seed must be nonzero, and `startedAt` must be a finite number of milliseconds since the Unix epoch. Otherwise `spawn` fails with `invalid-limit`, `error.Limit` or `Error::Limit`.

**Example: replay a release note.** The note's id and time come from the seed and the answer, so both runs print the same line.

```ts
// Run the cell twice with one seed and one answer.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()

const release = () => {
  const cell = sandbox.js.spawn(
    `
    const id = Math.random().toString(36).slice(2, 8)
    const version = await tools.version()
    text(\`\${version} \${id} \${new Date().toISOString()}\`)`,
    {
      deterministic: { seed: 7, startedAt: Date.UTC(2026, 11, 15) }, // [!code highlight]
    },
  )
  const call = cell.state.pending[0]!
  const state = cell.resolve({
    id: call.id,
    now: Date.UTC(2026, 11, 15, 9, 30),
    value: '1.4.0',
  })
  cell.close()
  return state.events[0]
}

console.log(release())
// { text: '1.4.0 tj1ffa 2026-12-15T09:30:00.000Z', type: 'text' }
```

```zig
// Run the cell twice with one seed and one answer.
// [!code highlight:5]
var cell = try sandbox.js.spawn(
    \\const id = Math.random().toString(36).slice(2, 8)
    \\const version = await tools.version()
    \\text(`${version} ${id} ${new Date().toISOString()}`)
, .{ .deterministic = .{ .seed = 7, .started_at = 1797292800000 } });
defer cell.deinit();
const call = cell.state().pending[0];
try cell.resolve(.{ .id = call.id, .now = 1797327000000, .value = "\"1.4.0\"" });
// 1.4.0 tj1ffa 2026-12-15T09:30:00.000Z
```

```rust
// Run the cell twice with one seed and one answer.
let mut cell = sandbox.js.spawn_with(
    "const id = Math.random().toString(36).slice(2, 8)
     const version = await tools.version()
     text(`${version} ${id} ${new Date().toISOString()}`)",
    SpawnOptions::default().deterministic(7, 1_797_292_800_000.0), // [!code highlight]
)?;
let id = cell.state().pending[0].id();
let state =
    cell.resolve_at(id, json!("1.4.0"), 1_797_327_000_000.0)?;
// [Output(Text("1.4.0 tj1ffa 2026-12-15T09:30:00.000Z"))]
```

```swift
// Run the cell twice with one seed and one answer.
let cell = try sandbox.js.spawn(
  """
  const id = Math.random().toString(36).slice(2, 8)
  const version = await tools.version()
  text(`${version} ${id} ${new Date().toISOString()}`)
  """,
  // [!code highlight:2]
  SpawnOptions(deterministic: Deterministic(
    seed: 7, startedAt: 1_797_292_800_000))
)
let id = cell.state.pending[0].id
let state = try cell.resolve(id, "1.4.0", now: 1_797_327_000_000)
precondition(state.events == [
  .output(.text("1.4.0 tj1ffa 2026-12-15T09:30:00.000Z"))
])
```

Each run prints `1.4.0 tj1ffa 2026-12-15T09:30:00.000Z`. A different seed draws a different id, and a different `now` stamps a different time.

**Rebuild a deterministic cell from its answers.** `cell.takeAnswers()` returns each call the cell settled since the last take, with its value or message and `now`. The loop's answers to supplied tools count too. Store them as JSON, and pass them to `spawn` with the same source and seed as `answers`. The new cell settles them in order and stops where the first run waited. Zig takes them as `.answers` from `Cell.takeAnswers`, Rust as `SpawnOptions::answers` and Swift as `SpawnOptions(answers:)`.

A replay checks each call the run makes against the stored answer. A different name or input, a missing call, or a run that ends first fails with `diverged`, `error.Diverged` or `Error::Diverged`. No tool or timer runs during the replay. Answers without `deterministic` fail with `invalid-limit`.

A [sync tool](#custom-tools) call records an answer with `sync: true`, in order with the others. Its call has id 0 and the name `tool.action`, and a failure records the message `Tool failed`. A replay returns the stored reply without running the tool. Synchronous file reads and crypto bytes record no answer.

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

const first = sandbox.js.spawn(source, { deterministic })
first.resolve({ id: 1, value: '1.4.0' })
const stored = JSON.stringify(first.takeAnswers()) // [!code highlight]
first.close()

const cell = sandbox.js.spawn(source, {
  answers: JSON.parse(stored), // [!code highlight]
  deterministic,
})
console.log(cell.resolve({ id: 2, value: true }).events)
// [{ text: 'ship 1.4.0 tj1ffa', type: 'text' }]
```

```zig
// Replay stored answers in a new cell.
var first = try sandbox.js.spawn(source, .{ .deterministic = seeded });
try first.resolve(.{ .id = 1, .value = "\"1.4.0\"" });
var answers = first.takeAnswers(); // [!code highlight]
defer answers.deinit();
first.deinit();

var cell = try sandbox.js.spawn(source, .{ .deterministic = seeded, .answers = answers.items }); // [!code highlight]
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
  source, SpawnOptions(deterministic: seeded))
try first.resolve(1, "1.4.0")
let stored = try Json.array(first.takeAnswers().map(\.json)).text // [!code highlight]

let answers = try (Json(parsing: stored)?.array ?? [])
  .map(Answer.init(json:))
// [!code highlight:2]
let cell = try sandbox.js.spawn(
  source, SpawnOptions(deterministic: seeded, answers: answers))
let state = try cell.resolve(2, true)
precondition(state.events == [.output(.text("ship 1.4.0 tj1ffa"))])
```

Each program prints `ship 1.4.0 tj1ffa`. The [TypeScript](https://github.com/wevm/zembed/blob/main/bindings/ts/examples/replay.ts), [Zig](https://github.com/wevm/zembed/blob/main/examples/replay.zig), [Rust](https://github.com/wevm/zembed/blob/main/bindings/rust/examples/replay.rs) and [Swift](https://github.com/wevm/zembed/blob/main/bindings/swift/Examples/Replay/main.swift) examples run it. The TypeScript, Rust and Swift JSON forms match, so answers move between them.

> **Arguments**
>
> A call with no argument has a `null` input and sets `omitted`. A call with an explicit `null` has the same input without that flag.
