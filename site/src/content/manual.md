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

**Example: settle a call by hand.**

```ts
// Check the request, then supply its answer.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const source = `text(await tools.market.price('ACME') * 2)`
const cell = sandbox.js.spawn(source)

const call = cell.state.pending[0]
if (call?.type !== 'tool') throw Error('Expected a tool call')
console.log(cell.state.status, call.name, call.input)

const state = cell.resolve({ id: call.id, value: 21 }) // [!code highlight]
console.log(state.status, state.events)
cell.close()
```

```zig
// Check the request, then supply its answer.
const source = "text(await tools.market.price('ACME') * 2)";
var cell = try sandbox.js.spawn(source, .{});
defer cell.deinit();

const call = cell.state().pending[0];
try std.testing.expectEqualStrings("market.price", call.tool);
try std.testing.expectEqualStrings("\"ACME\"", call.input);

try cell.resolve(.{ .id = call.id, .value = "21" }); // [!code highlight]
const state = cell.state();
try std.testing.expectEqual(.ok, state.status);
try std.testing.expectEqualStrings("42", state.events[0].output.text);
```

```rust
// Check the request, then supply its answer.
let source = "text(await tools.market.price('ACME') * 2)";
let mut cell = sandbox.js.spawn(source)?;

let [
    zembed::Call::Tool {
        id, tool, input, ..
    },
] = cell.state().pending.as_slice()
else {
    return Err("Expected a tool call".into());
};
assert_eq!(tool, "market.price");
assert_eq!(input, "ACME");

let state = cell.resolve(*id, 21)?; // [!code highlight]
assert_eq!(state.status, zembed::Status::Ok);
let output = zembed::Output::Text("42".into());
assert_eq!(state.events, [zembed::Event::Output(output)]);
```

The cell waits on `market.price` with the input `ACME`. After the answer it ends with `ok` and emits `42`. No registered handler ran.

**Example: reject a call.**

```ts
// The guest catches the rejection like any rejected promise.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const cell = sandbox.js.spawn(`
  try {
    await tools.lookup('Ada')
  } catch (error) {
    text(error.message)
  }
`)

const call = cell.state.pending[0]
if (call?.type !== 'tool') throw Error('Expected a lookup')
const state = cell.reject({ id: call.id, message: 'Unavailable' }) // [!code highlight]

console.log(state.status, state.events)
cell.close()
```

```zig
// The guest catches the rejection like any rejected promise.
var cell = try sandbox.js.spawn(
    \\try {
    \\  await tools.lookup('Ada')
    \\} catch (error) {
    \\  text(error.message)
    \\}
, .{});
defer cell.deinit();

const id = cell.state().pending[0].id;
try cell.reject(.{ .id = id, .message = "Unavailable" }); // [!code highlight]

std.debug.print("{s}\n", .{cell.state().events[0].output.text});
```

```rust
// The guest catches the rejection like any rejected promise.
let source = "
    try {
      await tools.lookup('Ada')
    } catch (error) {
      text(error.message)
    }
";
let mut cell = sandbox.js.spawn(source)?;

let id = cell.state().pending[0].id();
let state = cell.reject(id, "Unavailable")?; // [!code highlight]

assert_eq!(state.status, zembed::Status::Ok);
let output = zembed::Output::Text("Unavailable".into());
assert_eq!(state.events, [zembed::Event::Output(output)]);
```

The guest catches the error, emits `Unavailable` and ends with `ok`. An uncaught rejection fails the cell instead.

> **Arguments**
>
> A call with no argument has a `null` input and sets `omitted`. A call with an explicit `null` has the same input without that flag.
