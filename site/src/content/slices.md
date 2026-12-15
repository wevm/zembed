# Slices

A slice returns control to the host after a fixed amount of interpreter work, even when the guest never awaits. A harness uses slices to share execution time across cells or to save a long computation midway.

Set `limits.slice` to a positive fuel amount on `sandbox.js.spawn` or `session.spawn`. The cell stops with `paused` each time a slice runs out. Call `proceed()` to run the next slice, or take a [snapshot](#snapshots) first.

Every slice draws from one fuel budget, set with `limits.maxChecks`. Each check adds 10,000 fuel to the first 10,000. The cell stops with `limited` once the budget runs out, however many slices it took.

A pause carries no events. The final events arrive at the next `waiting` or terminal stop.

**Example: pause and resume a long sum.**

```ts
// Sum the integers from 1 through 10,000 in slices of 1,001 fuel units.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const sum = sandbox.js.spawn(
  `let n = 0
  for (let i = 1; i <= 10000; i++) n += i
  text(n)`,
  { limits: { maxChecks: 100, slice: 1001 } },
)
try {
  let state = sum.state
  let pauses = 0
  while (state.status === 'paused') {
    pauses++
    state = sum.proceed()
  }
  console.log(pauses > 0, state.status, state.events)
} finally {
  sum.close()
}
```

```zig
// Sum the integers from 1 through 10,000 in slices of 1,001 fuel units.
var sum = try sandbox.js.spawn(
    \\let n = 0
    \\for (let i = 1; i <= 10000; i++) n += i
    \\text(n)
, .{ .limits = .{ .slice = 1001, .max_checks = 100 } });
defer sum.deinit();
std.debug.assert(sum.state().status == .paused);
while (sum.state().status == .paused) try sum.proceed();
std.debug.print("{s}\n", .{sum.state().events[0].output.text});
```

```rust
// Sum the integers from 1 through 10,000 in slices of 1,001 fuel units.
let mut sum = sandbox.js.spawn_with(
    "let n = 0; for (let i = 1; i <= 10000; i++) n += i; text(n)",
    zembed::SpawnOptions::default().slice(1001).max_checks(100),
)?;
assert_eq!(sum.state().status, zembed::Status::Paused);
while sum.state().status == zembed::Status::Paused {
    sum.proceed()?;
}
assert_eq!(sum.state().events, [zembed::Event::Output(zembed::Output::Text("50005000".into()))]);
```

The first stop is `paused`. The last stop is `ok` with the text `50005000`, the sum of the integers from 1 through 10,000.

> **Scheduling**
>
> A host can run another cell between two calls to `proceed`. A fresh `exec` run and a `session.exec` turn slice at 10,000 fuel units by default and resume on their own.
