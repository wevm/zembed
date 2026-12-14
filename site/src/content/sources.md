# Clocks and data

The Web and Node images accept `sandbox.clock` with `wall()` and `monotonic()` callbacks that return milliseconds. Use wall time for dates and monotonic time for elapsed intervals.

Supply `sandbox.random.number()` for numeric draws and `sandbox.random.bytes(length)` for byte requests. Keep the sources separate. A numeric generator is not a substitute for cryptographic bytes.

For repeatable recovery, keep the sequence of observations with the application journal. Resume from the matching position. A snapshot cannot rewind an external clock or provider.

**Example: compare the clocks of a fresh run and a manual cell.**

```js
// Compare a fresh run with a cell on a recorded clock.
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

await using os = await Os.create({
  programs: [javascript({
    lib: ['node'],
    sandbox: { clock: { wall: () => 111, monotonic: () => 22 } },
  })],
})
const source = 'text([Date.now(), performance.now()])'
console.log((await os.js.exec({ source })).output)
const cell = os.js.spawn({ source })
try {
  console.log(cell.state.events)
} finally {
  cell.close()
}
```

```zig
// Build with -Dlib=node and supply both clocks.
const Clock = struct {
    fn wall(_: ?*anyopaque) f64 { return 111; }
    fn tick(_: ?*anyopaque) f64 { return 22; }
};
var os = try sdk.Os.create(init.gpa, init.io, .{
    .programs = .{sdk.javascript(.{ .sandbox = .{
        .clock = .{ .wall = Clock.wall, .monotonic = Clock.tick },
    } })},
});
defer os.deinit();
const source = "text([Date.now(), performance.now()])";
var fresh = try os.js.exec(.{ .source = source });
defer fresh.deinit();
var cell = try os.js.spawn(.{ .source = source });
defer cell.deinit();
std.debug.print("{s} {s}\n", .{fresh.output[0].text, cell.state().events[0].output.text});
```

```rust
// Enable the node feature for the matching image.
use std::sync::Arc;
let mut program = os::Program::default();
program.sandbox.clock = Some(zembed::Clock {
    wall: Arc::new(|| 111.0), monotonic: Arc::new(|| 22.0),
});
let os = Os::create(os::Create { programs: [program], ..Default::default() })?;
let source = "text([Date.now(), performance.now()])";
let fresh = os.js.exec(os::Exec { source, ..Default::default() }).await?;
assert_eq!(fresh.output, [zembed::Output::Text("[0,0]".into())]);
let cell = os.js.spawn(zembed::SpawnOptions { source, ..Default::default() })?;
assert_eq!(cell.state().events, [zembed::Event::Output(
    zembed::Output::Text("[111,22]".into())
)]);
```

The fresh run emits `[0,0]`. The manual cell emits `[111,22]`. A session also inherits the registered clock.

> **Scope**
>
> A narrower set of access grants does not replace the runtime’s clock or random callbacks. Keep a provider’s journal scoped to the run.
