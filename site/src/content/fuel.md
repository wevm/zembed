# Set resource limits

Set per-run ceilings on the sandbox. Lower either ceiling on a view or for one request. Fuel counts interpreter work, including setup. It does not measure elapsed time or charge for a slow host tool.

Fresh runs take an exact positive integer for fuel. The sandbox defaults to 10 billion fuel units and 64 MiB of guest heap. The minimum sandbox heap is 2 MiB. Both defaults also serve as upper bounds.

**Concurrent handlers.** A sandbox shares 256 handler slots across its views. A direct TypeScript call reports `limit` when all slots are busy. In TypeScript, a handler that ignores cancellation still occupies its slot. Honor its `signal` when calling another service.

**Nested calls.** One invocation tree permits 256 calls, 16 levels and 64 MiB of JSON inputs and replies. A settled call releases its slot but still counts toward those totals.

Manual cells and sessions require at least 20,000 fuel. They round the ceiling down to whole 10,000-unit intervals. A positive `maxChecks` adds that many intervals to the first one. A [slice](#slices) controls when the host regains control within that budget.

**Example: stop an infinite loop.**

```js
// Bound a loop even if the guest never awaits a tool.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create({
  limits: { fuel: 1_000_000, memoryBytes: 8 << 20 },
})
const result = await sandbox.js.exec('for (;;) {}', { limits: { fuel: 21_000 } })
if (result.status === 'limited') console.log(result.limit)
```

```zig
// Lower the ceiling for this request only.
var diag: sdk.Diagnostics = .init(init.gpa);
defer diag.deinit();
const options: sdk.Sandbox.Exec = .{ .limits = .{ .fuel = 21_000 }, .diagnostics = &diag };
try std.testing.expectError(error.Limited, sandbox.js.exec("for (;;) {}", options));
std.debug.assert(diag.limit == .fuel);
```

```rust
// Lower the ceiling for this request only.
let result = sandbox.js.exec_with("for (;;) {}", sandbox::Exec::default().fuel(21_000)).await;
assert!(matches!(result, Err(zembed::RunError::Limited { limit: sandbox::Limit::Fuel, .. })));
```

The run stops at its own ceiling of 21,000 units and reports `fuel`.

> **Restore**
>
> A lower ceiling counts past work. The [fuel research](https://github.com/wevm/zembed/tree/f602298/specs/javascript/032-sandbox/research) explains the arithmetic.
