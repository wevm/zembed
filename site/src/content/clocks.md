# Clocks and randomness

Every run reads the host's clocks and entropy by default, as Node.js and browsers do. `Date`, `performance.now()`, `Math.random()` and `crypto` behave as a script expects.

Pass `clock` and `random` to `Sandbox.create` to replace them, for example with a replay journal. `clock.wall()` and `clock.monotonic()` return milliseconds. `random.number()` returns a number in [0, 1), and `random.bytes(length)` fills `crypto` requests. A number outside that range reads as 0.

Fresh runs, nested runs, manual cells and sessions all read the same sources. `performance.now()` starts at 0 from the monotonic reading at the start of a run, and a restored cell keeps its original origin. The sources belong to the sandbox, so a [view](#scopes) cannot remove them.

For a repeatable recovery, keep each observation in the application's journal and resume from the matching position. A snapshot cannot rewind an external clock.

**Example: replay a recorded clock and random source.** A fresh run and a manual cell both read the replacement sources.

```ts
// Every kind of run reads the same sources.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create({
  clock: { monotonic: () => 22, wall: () => 111 },
  random: { bytes: (length) => new Uint8Array(length), number: () => 0.25 },
})
const source = 'text([Date.now(), performance.now(), Math.random()])'
console.log((await sandbox.js.exec(source)).output)
const cell = sandbox.js.spawn(source)
console.log(cell.state.events)
cell.close()
```

```zig
// The host owns each source's context for the sandbox's lifetime.
const Journal = struct {
    fn wall(_: ?*anyopaque) f64 {
        return 111;
    }
    fn tick(_: ?*anyopaque) f64 {
        return 22;
    }
    fn number(_: ?*anyopaque) f64 {
        return 0.25;
    }
    fn bytes(_: ?*anyopaque, out: []u8) bool {
        @memset(out, 0);
        return true;
    }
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
try std.testing.expectEqualStrings("[111,0,0.25]", fresh.output[0].text);
try std.testing.expectEqualStrings("[111,0,0.25]", cell.state().events[0].output.text);
```

```rust
// Clock and Random hold plain closures behind Arc.
use std::sync::Arc;
let sandbox = Sandbox::create(sandbox::Create {
    clock: Some(zembed::Clock { wall: Arc::new(|| 111.0), monotonic: Arc::new(|| 22.0) }),
    random: Some(zembed::Random {
        number: Arc::new(|| 0.25),
        bytes: Arc::new(|out| {
            out.fill(0);
            true
        }),
    }),
    ..Default::default()
})?;
let source = "text([Date.now(), performance.now(), Math.random()])";
let fresh = sandbox.js.exec(source).await?;
assert_eq!(fresh.output, [zembed::Output::Text("[111,0,0.25]".into())]);
let cell = sandbox.js.spawn(source)?;
let expected = zembed::Event::Output(zembed::Output::Text("[111,0,0.25]".into()));
assert_eq!(cell.state().events, [expected]);
```

Both runs print `[111,0,0.25]`. A session turn and a nested `sandbox.js.exec` print the same.

> **Raw WebAssembly hosts**
>
> A host that drives `zembed-cell.wasm` directly provides the `zembed.journal` import. The SDKs provide it already.
