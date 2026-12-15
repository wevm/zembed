# Resource limits

Limits bound how much work and memory one run may use. Set them on the sandbox, lower them on a [view](#scopes), and lower them again for a single run.

|Limit|Counts|Default and ceiling|
|---|---|---|
|`fuel`|Interpreter work, including setup|10 billion units|
|`memoryBytes`|The guest heap|64 MiB, at least 2 MiB|

Fuel counts what the interpreter does, not elapsed time. A slow host tool costs no fuel, so use [cancellation](#cancellation) to bound time. The defaults are also the upper bounds, and a scope can only lower them.

Every run also has fixed caps. A run and the actions and nested runs it starts make at most 256 action calls, nest at most 16 levels and exchange at most 64 MiB of JSON. A run emits at most 16 MiB of output. Reaching a cap stops the run with `limited` and names `operations` or `outputBytes`.

Fresh runs take an exact positive fuel count. Manual cells and sessions need at least 20,000 fuel and round the ceiling down to whole 10,000-unit intervals. A [slice](#slices) decides when the host regains control within that budget.

**Example: stop an infinite loop.** The sandbox allows 1 million fuel units, and one run lowers that to 21,000.

```ts
// Lower the fuel for one run and stop a loop that never awaits.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create({
  limits: { fuel: 1_000_000 },
})

const limits = { fuel: 21_000 }
const result = await sandbox.js.exec('for (;;) {}', { limits }) // [!code highlight]

if (result.status === 'limited') console.log(result.limit)
```

```zig
// Lower the fuel for one run and stop a loop that never awaits.
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .limits = .{ .fuel = 1_000_000 },
});
defer sandbox.deinit();
var diag: sdk.Diagnostics = .init(init.gpa);
defer diag.deinit();

const options: sdk.Sandbox.Exec = .{
    .limits = .{ .fuel = 21_000 }, // [!code highlight]
    .diagnostics = &diag,
};
const run = sandbox.js.exec("for (;;) {}", options);
try std.testing.expectError(error.Limited, run);

try std.testing.expect(diag.limit.? == .fuel);
```

```rust
// Lower the fuel for one run and stop a loop that never awaits.
let sandbox = Sandbox::create(sandbox::Create {
    limits: sandbox::Limits {
        fuel: Some(1_000_000),
        ..Default::default()
    },
    ..Default::default()
})?;

let once = sandbox::Exec::default().fuel(21_000);
let result = sandbox.js.exec_with("for (;;) {}", once).await; // [!code highlight]

assert!(matches!(
    result,
    Err(zembed::RunError::Limited {
        limit: sandbox::Limit::Fuel,
        ..
    })
));
```

The run stops at its own ceiling of 21,000 units and reports `fuel`.

> **Restore**
>
> A restored cell keeps the fuel it already spent. The [fuel research](https://github.com/wevm/zembed/tree/934955c/specs/javascript/032-sandbox/research) explains the arithmetic.
