# Clocks and randomness

Every run reads the host's clocks and entropy by default, as Node.js and browsers do. `Date`, `performance.now()`, `Math.random()` and `crypto` behave as a script expects.

Pass `clock` and `random` to `Sandbox.create` to replace them, for example with a replay journal. `clock.wall()` and `clock.monotonic()` return milliseconds. `random.bytes(length)` fills `crypto` requests. `random.number()` returns a number in [0, 1), and a number outside that range reads as 0.

Without `number`, each `Math.random()` draws 53 bits from `bytes`. A host with only an entropy source, such as bare WebAssembly, passes just `bytes`.

Fresh runs, nested runs, manual cells and sessions all read the same sources. `performance.now()` starts at 0 from the monotonic reading at the start of a run, and a restored cell keeps its original origin. The sources belong to the sandbox, so a [view](#scopes) cannot remove them.

For a repeatable recovery, keep each observation in the application's journal and resume from the matching position. A snapshot cannot rewind an external clock. A [deterministic cell](#manual) records each clock reading in its answers and draws from its own seed, so a replay from its answers repeats both.

**Example: replay a recorded clock and random source.** The sources return the values a journal recorded on 1 January 2026. The script stamps a receipt with them.

```ts
// Replay the recorded time and draw, then stamp a receipt.
import { Sandbox } from 'zembed'

// [!code highlight:7]
await using sandbox = await Sandbox.create({
  clock: { monotonic: () => 0, wall: () => 1_767_225_600_000 },
  random: {
    bytes: (length: number) => new Uint8Array(length),
    number: () => 0.25,
  },
})

const result = await sandbox.js.exec(
  'text([new Date().toISOString(), Math.random()])',
)
console.log(result.output)
// [{ text: '["2026-01-01T00:00:00.000Z",0.25]', type: 'text' }]
```

```zig
// Replay the recorded time and draw, then stamp a receipt.
const Journal = struct {
    fn wall(_: ?*anyopaque) f64 {
        return 1_767_225_600_000;
    }
    fn monotonic(_: ?*anyopaque) f64 {
        return 0;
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
    // [!code highlight:2]
    .clock = .{ .wall = Journal.wall, .monotonic = Journal.monotonic },
    .random = .{ .number = Journal.number, .bytes = Journal.bytes },
});
defer sandbox.deinit();

var result = try sandbox.js.exec(
    "text([new Date().toISOString(), Math.random()])",
    .{},
);
defer result.deinit();
std.debug.print("{s}\n", .{result.output[0].text});
// ["2026-01-01T00:00:00.000Z",0.25]
```

```rust
// Replay the recorded time and draw, then stamp a receipt.
use std::sync::Arc;
let sandbox = Sandbox::create(sandbox::Create {
    // [!code highlight:4]
    clock: Some(zembed::Clock {
        wall: Arc::new(|| 1_767_225_600_000.0),
        monotonic: Arc::new(|| 0.0),
    }),
    random: Some(zembed::Random {
        number: Some(Arc::new(|| 0.25)),
        bytes: Arc::new(|out| {
            out.fill(0);
            true
        }),
    }),
    ..Default::default()
})?;

let result = sandbox
    .js
    .exec("text([new Date().toISOString(), Math.random()])")
    .await?;
assert_eq!(
    result.output,
    [zembed::Output::Text(
        r#"["2026-01-01T00:00:00.000Z",0.25]"#.into()
    )]
);
```

```swift
// Replay the recorded time and draw, then stamp a receipt.
let sandbox = try await Sandbox.create(
  Create(
    // [!code highlight]
    clock: Clock(wall: { 1_767_225_600_000 }, monotonic: { 0 }),
    random: Random(number: { 0.25 }) { bytes in
      for index in bytes.indices { bytes[index] = 0 }
      return true
    }))

let result = try await sandbox.js.exec(
  "text([new Date().toISOString(), Math.random()])")
precondition(
  result.output == [.text(#"["2026-01-01T00:00:00.000Z",0.25]"#)])
```

The script prints `["2026-01-01T00:00:00.000Z",0.25]`. A manual cell, a session turn and a nested `tools.js.exec` print the same.

> **Raw WebAssembly hosts**
>
> A host that drives `zembed-core.wasm` directly provides the `zembed.host_wall`, `zembed.host_monotonic` and `zembed.host_number` imports. The SDKs provide them already.
