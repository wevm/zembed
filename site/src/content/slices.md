# Slices

A slice returns control to the host after a fixed amount of interpreter work, even when the guest never awaits. A harness uses slices to share execution time across cells or to save a long computation midway.

Set `limits.slice` to a positive fuel amount on `sandbox.js.spawn` or `session.spawn`. The cell stops with `paused` each time a slice runs out. Call `proceed()` to run the next slice, or take a [snapshot](#snapshots) first.

Every slice draws from one fuel budget, set with `limits.maxChecks`. Each check adds 10,000 fuel to the first 10,000. The cell stops with `limited` once the budget runs out, however many slices it took.

A pause carries no events. The final events arrive at the next `waiting` or terminal stop.

**Example: run a long sum in slices.** The loop never awaits, yet the cell pauses every 1,001 fuel units until the sum is done.

```ts
// Sum the integers from 1 through 10,000 in slices of 1,001 fuel.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const source = `
  let total = 0
  for (let i = 1; i <= 10000; i++) total += i
  text(total)
`
const limits = { maxChecks: 100, slice: 1001 } // [!code highlight]
const sum = sandbox.js.spawn(source, { limits })

let state = sum.state
while (state.status === 'paused') state = sum.proceed() // [!code highlight]
console.log(state.status, state.events)
```

```zig
// Sum the integers from 1 through 10,000 in slices of 1,001 fuel.
const source =
    \\let total = 0
    \\for (let i = 1; i <= 10000; i++) total += i
    \\text(total)
;
var sum = try sandbox.js.spawn(source, .{
    .limits = .{ .slice = 1001, .max_checks = 100 }, // [!code highlight]
});
defer sum.deinit();

while (sum.state().status == .paused) try sum.proceed(); // [!code highlight]
std.debug.print("{s}\n", .{sum.state().events[0].output.text});
```

```rust
// Sum the integers from 1 through 10,000 in slices of 1,001 fuel.
use zembed::{Event, Output, SpawnOptions, Status};
let source = "
    let total = 0
    for (let i = 1; i <= 10000; i++) total += i
    text(total)
";
let options = SpawnOptions::default().slice(1001).max_checks(100); // [!code highlight]
let mut sum = sandbox.js.spawn_with(source, options)?;

// [!code highlight:3]
while sum.state().status == Status::Paused {
    sum.proceed()?;
}
let output = Output::Text("50005000".into());
assert_eq!(sum.state().events, [Event::Output(output)]);
```

After the last slice the cell ends with `ok` and emits `50005000`, the sum of the integers from 1 through 10,000.

> **Scheduling**
>
> A host can run another cell between two calls to `proceed`. A fresh `exec` run and a `session.exec` turn slice at 10,000 fuel units by default and resume on their own.
