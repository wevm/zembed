# Sessions

A session keeps one JavaScript realm across turns, so a harness can build state step by step. Globals, closures and [stored values](#storage) persist from one turn to the next.

`sandbox.js.session.create(options?)` allocates the realm and runs nothing. `session.exec(source, options?)` drives one turn to the end, dispatches its tool calls and returns a [result](#errors). Each turn has its own output and its own fuel budget. `session.spawn` starts a [manual turn](#manual) instead.

**A session runs one turn at a time.** A second turn while one runs fails with `busy` in TypeScript and `SessionUnavailable` in Zig and Rust. An uncaught guest exception fails the turn and leaves the realm usable.

**Restore a trusted checkpoint after a hard stop.** A fuel stop, a cancellation or an abandoned manual turn leaves the session unavailable. `session.snapshot()` copies the realm while it is idle, paused or waiting. `sandbox.js.session.restore({ snapshot })` resumes the copy in a new session.

After a restore, settle the restored turn through `session.current` before starting another one. An idle session has no current turn. Close each session with `session.close()`, which also clears its [listeners](#session-events).

**Example: share a global between turns.**

```ts
// The second turn reads the first turn's global.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const session = sandbox.js.session.create() // [!code highlight]

await session.exec('globalThis.price = 21')
const next = await session.exec('text(price * 2)')
console.log(next.output)
```

```zig
// The second turn reads the first turn's global.
var session = try sandbox.js.session.create(.{}); // [!code highlight]
defer session.deinit();

var first = try session.exec("globalThis.price = 21", .{});
defer first.deinit();
var next = try session.exec("text(price * 2)", .{});
defer next.deinit();

std.debug.print("{s}\n", .{next.output[0].text});
```

```rust
// The second turn reads the first turn's global.
let mut session = sandbox.js.new_session()?; // [!code highlight]

session.exec("globalThis.price = 21").await?;
let next = session.exec("text(price * 2)").await?;

assert_eq!(next.output, [zembed::Output::Text("42".into())]);
```

The first turn emits nothing. The second emits `42`.

**Example: restore a session into a new one.**

```ts
// Snapshot a closure and its variable, then restore them.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const session = sandbox.js.session.create()
await session.exec('let n = 41; globalThis.next = () => ++n')
const snapshot = session.snapshot() // [!code highlight]
session.close()

const resumed = sandbox.js.session.restore({ snapshot }) // [!code highlight]
console.log(resumed.current)
const result = await resumed.exec('text(next())')
console.log(result.output)
```

```zig
// Snapshot a closure and its variable, then restore them.
var bytes: std.Io.Writer.Allocating = .init(init.gpa);
defer bytes.deinit();
{
    var session = try sandbox.js.session.create(.{});
    defer session.deinit();
    const source = "let n = 41; globalThis.next = () => ++n";
    var first = try session.exec(source, .{});
    defer first.deinit();
    try session.snapshot(&bytes.writer); // [!code highlight]
}

var resumed = try sandbox.js.session.restore(bytes.written()); // [!code highlight]
defer resumed.deinit();
std.debug.assert(resumed.current() == null);
var result = try resumed.exec("text(next())", .{});
defer result.deinit();

std.debug.print("{s}\n", .{result.output[0].text});
```

```rust
// Snapshot a closure and its variable, then restore them.
let mut session = sandbox.js.new_session()?;
let source = "let n = 41; globalThis.next = () => ++n";
session.exec(source).await?;
let bytes = session.snapshot()?; // [!code highlight]
drop(session);

let mut resumed = sandbox.js.session().restore(&bytes)?; // [!code highlight]
assert!(resumed.current().is_none());
let result = resumed.exec("text(next())").await?;

assert_eq!(result.output, [zembed::Output::Text("42".into())]);
```

The restored session has no current turn. Its first turn calls the saved closure and emits `42`.

> **Object identity**
>
> A snapshot keeps the whole realm, so two variables that refer to one object still share it after restore. Saving each variable as separate JSON would split them.
