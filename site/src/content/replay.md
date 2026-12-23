# Deterministic replay

A deterministic cell runs the same way whenever it receives the same answers, so stored answers rebuild it.

```mermaid
sequenceDiagram
  participant One as Run one
  participant Host
  participant Two as Run two
  One->>Host: takeAnswers()
  Host->>Host: store JSON
  Host->>Two: spawn with answers
  Two->>Two: replay, no tools run
  Two-->>Host: waits at same call
```

Pass `deterministic: { seed, startedAt }` to `spawn`. `Math.random()` and `crypto` draw from `seed`. `Date` and `performance.now()` read the sandbox's clock in whole milliseconds, and the clock never runs backwards. `resolve({ id, value, now })` raises the clock to `now` before the guest reads the answer.

`cell.takeAnswers()` returns each call settled since the last take, including the loop's answers to supplied tools. Pass them to `spawn` as `answers` with the same source, seed and `id`. The new cell stops where the first run waited. A different call, a missing call or an early end fails with `diverged`.

**Example: replay a release note.** The note's id comes from the seed and its time from the clock.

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

Each program prints `1.4.0 tj1ffa`, and the replay publishes the same note. A different seed draws a different id.

**Clock reads record answers too.** The reads between two answers form one `{ type: 'clock' }` answer. A busy loop adds about one reading per millisecond, so take the answers at each wait.

**Sync tools and Node files record answers.** A replay returns the stored reply or file data without running the tool or repeating writes. Keep each `js.leaf` entry with its `tools.js.exec` result, since it reserves the child's call IDs.

**Example: resume after a restart.** The first process stores its answers, and the next replays them and waits on `approve` again.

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

Each program prints `ship 1.4.0 tj1ffa`. The TypeScript, Rust and Swift JSON forms match, so answers move between them.

**Pass the same `id` to every run.** Answers without `id` fail with `diverged`, since the replay issues the first run's operation IDs. For a tape recorded without one, pass the operation ID's text before its first `/`.

> **Snapshots**
>
> A snapshot keeps the clock and the generator, so a restored cell continues the same sequence.
