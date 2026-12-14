# Persistent sessions

A session keeps one JavaScript environment, or realm, across turns. Each turn has its own output and budget.

Run one turn at a time. A second turn fails with `busy`. Ordinary guest errors can leave the realm usable. After fuel exhaustion, cancellation or abandonment of a pending turn, return to a trusted checkpoint.

Save the session while idle, paused or waiting. After restore, resume the `current` cell before starting another turn. An idle session has no current cell.

**Example: share a global between turns.**

```js
// Each turn has its own output.
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

await using os = await Os.create({ programs: [javascript()] })
const session = os.js.session.create()
try {
  await session.exec({ source: 'globalThis.n = 41' })
  console.log((await session.exec({ source: 'text(++n)' })).output)
} finally {
  session.close()
}
```

```zig
// Both modules use one session.
var session = try os.js.session.create(.{});
defer session.deinit();
var first = try session.exec(.{ .source = "globalThis.n = 41" });
defer first.deinit();
var second = try session.exec(.{ .source = "text(++n)" });
defer second.deinit();
std.debug.print("{s}\n", .{second.output[0].text});
```

```rust
// Both modules use one session.
use zembed::{ExecOptions, TurnOptions};
let mut session = os.js.session().create(Default::default())?;
for source in ["globalThis.n = 41", "text(++n)"] {
    let result = session.exec(ExecOptions {
        spawn: TurnOptions { source, ..Default::default() },
        ..Default::default()
    }).await?;
    assert_eq!(result.status, zembed::Status::Done);
}
```

The first turn emits nothing. The second increments `n` and emits `42`.

**Example: restore a closure across turns.**

```js
// Save a function and the variable it captures.
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

await using os = await Os.create({ programs: [javascript()] })
const session = os.js.session.create()
const snapshot = await (async () => {
  try {
    const first = await session.exec({
      source: 'let n = 41; globalThis.next = () => ++n',
    })
    if (first.status === 'failed') throw Error(first.error.message)
    return session.snapshot()
  } finally {
    session.close()
  }
})()
const resumed = os.js.session.restore({ snapshot })
try {
  console.log((await resumed.exec({ source: 'text(next())' })).output)
} finally {
  resumed.close()
}
```

```zig
// Keep the snapshot buffer alive across the two sessions.
var bytes: std.Io.Writer.Allocating = .init(init.gpa);
defer bytes.deinit();
{
    var session = try os.js.session.create(.{});
    defer session.deinit();
    var first = try session.exec(.{
        .source = "let n = 41; globalThis.next = () => ++n",
    });
    defer first.deinit();
    try session.snapshot(&bytes.writer);
}
var resumed = try os.js.session.restore(bytes.written());
defer resumed.deinit();
var result = try resumed.exec(.{ .source = "text(next())" });
defer result.deinit();
std.debug.print("{s}\n", .{result.output[0].text});
```

```rust
// An idle checkpoint needs no pending answer.
use zembed::{ExecOptions, TurnOptions};
let mut session = os.js.session().create(Default::default())?;
session.exec(ExecOptions {
    spawn: TurnOptions {
        source: "let n = 41; globalThis.next = () => ++n",
        ..Default::default()
    }, ..Default::default()
}).await?;
let bytes = session.snapshot()?;
drop(session);
let mut resumed = os.js.session().restore(&bytes)?;
assert!(resumed.current().is_none());
let result = resumed.exec(ExecOptions {
    spawn: TurnOptions { source: "text(next())", ..Default::default() },
    ..Default::default()
}).await?;
assert_eq!(result.output, [zembed::Output::Text("42".into())]);
```

The new session emits `42`. The checkpoint preserves the closure and its variable together.

> **Object identity**
>
> Two variables may refer to one object. The [checkpoint research](https://github.com/wevm/zembed/tree/f602298/specs/javascript/018-cells/research) shows why saving each variable as separate JSON would change the answer.
