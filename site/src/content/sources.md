# Clocks and data

Every run reads the host's clocks and entropy by default, as Node and browsers do. `Date`, `performance.now()`, `Math.random()` and `crypto` behave as the guest expects.

Pass `clock` and `random` when creating the sandbox to replace them, for example with a replay journal. `clock.wall()` and `clock.monotonic()` return milliseconds. `random.number()` returns a number in [0, 1), and `random.bytes(length)` fills `crypto` requests. A number outside that range reads as 0.

Fresh runs, nested runs, manual cells and sessions all read the same sources, in every image. `performance.now()` starts at 0 from the monotonic reading at the start of a run. A restored cell keeps its original origin.

For repeatable recovery, keep the sequence of observations with the application journal. Resume from the matching position. A snapshot cannot rewind an external clock or provider.

**Example: replay a recorded clock and random source.**

```js
// Every run kind reads the same sources.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create({
  clock: { wall: () => 111, monotonic: () => 22 },
  random: { number: () => 0.25, bytes: (n) => new Uint8Array(n) },
})
const source = 'text([Date.now(), performance.now(), Math.random()])'
console.log((await sandbox.js.exec(source)).output)
const cell = sandbox.js.spawn(source)
try {
  console.log(cell.state.events)
} finally {
  cell.close()
}
```

```zig
// The host owns each source's context for the sandbox's lifetime.
const Journal = struct {
    fn wall(_: ?*anyopaque) f64 { return 111; }
    fn tick(_: ?*anyopaque) f64 { return 22; }
    fn number(_: ?*anyopaque) f64 { return 0.25; }
    fn bytes(_: ?*anyopaque, out: []u8) bool { @memset(out, 0); return true; }
};
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .clock = .{ .wall = Journal.wall, .monotonic = Journal.tick },
    .random = .{ .number = Journal.number, .bytes = Journal.bytes },
});
defer sandbox.deinit();
const source = "text([Date.now(), performance.now(), Math.random()])";
var fresh = try sandbox.js.exec(source, .{});
defer fresh.deinit();
var cell = try sandbox.js.spawn(source, .{});
defer cell.deinit();
std.debug.print("{s} {s}\n", .{fresh.output[0].text, cell.state().events[0].output.text});
```

```rust
// Clock and Random are plain closures behind Arc.
use std::sync::Arc;
let sandbox = Sandbox::create(sandbox::Create {
    clock: Some(zembed::Clock { wall: Arc::new(|| 111.0), monotonic: Arc::new(|| 22.0) }),
    random: Some(zembed::Random {
        number: Arc::new(|| 0.25),
        bytes: Arc::new(|out| { out.fill(0); true }),
    }),
    ..sandbox::Create::default()
})?;
let source = "text([Date.now(), performance.now(), Math.random()])";
let fresh = sandbox.js.exec(source).await?;
assert_eq!(fresh.output, [zembed::Output::Text("[111,0,0.25]".into())]);
let cell = sandbox.js.spawn(source)?;
assert_eq!(cell.state().events, [zembed::Event::Output(
    zembed::Output::Text("[111,0,0.25]".into())
)]);
```

Both runs emit `[111,0,0.25]`. A session turn and a nested `sandbox.js.exec` emit the same.

> **Scope**
>
> Sources belong to the sandbox, not to a grant. A narrower scope keeps them. Keep a journal's position with the run that reads it.
