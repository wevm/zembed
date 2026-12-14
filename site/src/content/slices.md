# Slices

A positive `slice` returns control to the host after a fixed amount of interpreter work, even without `await`. Call `proceed()` to resume a paused cell. Each slice counts against the same total fuel budget.

**Example: pause and resume a sum.** The diagram shows a transfer between workers. The code below resumes the same cell locally.

![Worker A pauses after iteration 5000. Worker B restores the snapshot and starts iteration 5001.](/slice.svg)

```js
// Sum the integers from 1 through 10,000.
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

await using os = await Os.create({ programs: [javascript()] })
const sum = os.js.spawn({
  limits: { slice: 1001, maxChecks: 100 },
  source: `
    let n = 0
    for (let i = 1; i <= 10000; i++) n += i
    text(n)
  `,
})
try {
  let state = sum.state
  console.log(state.status)
  while (state.status === 'paused')
    state = sum.proceed()
  console.log(state.status, state.events)
} finally {
  sum.close()
}
```

```zig
// Each call advances the same loop.
var sum = try os.js.spawn(.{
    .limits = .{ .slice = 1001, .max_checks = 100 },
    .source = "let n=0; for(let i=1;i<=10000;i++) n+=i; text(n)",
});
defer sum.deinit();
while (sum.state().status == .paused) try sum.proceed();
std.debug.print("{s}\n", .{sum.state().events[0].output.text});
```

```rust
// Drain the output once, after the last slice.
let mut sum = os.js.spawn(zembed::SpawnOptions {
    limits: zembed::Limits { slice: 1001, max_checks: 100, ..Default::default() },
    source: "let n=0; for(let i=1;i<=10000;i++) n+=i; text(n)",
    ..Default::default()
})?;
while sum.state().status == zembed::Status::Paused {
    sum.proceed()?;
}
assert_eq!(sum.drain_events().next(), Some(zembed::Event::Output(
    zembed::Output::Text("50005000".into())
)));
```

The first stop is `paused`. The final stop is `done` and the text is `50005000`, the sum of the integers from 1 through 10,000. An interactive scheduler can enqueue another worker between calls to `proceed`.

> **Scheduling**
>
> Scheduling each slice separately lets the host share execution time across cells.
