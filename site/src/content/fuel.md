# Limits

Set per-run ceilings on the machine. Lower either ceiling on a view or for one request. Fuel counts interpreter work, including setup. It does not measure elapsed time or charge for a slow host tool.

Fresh runs take an exact positive integer for fuel. The OS defaults to 10 billion fuel units and 64 MiB of guest heap. The minimum OS heap is 2 MiB. Both defaults also serve as upper bounds.

Manual cells and sessions require at least 20,000 fuel. They round the ceiling down to whole 10,000-unit intervals. A positive `maxChecks` adds that many intervals to the first one. A [slice](#slices) controls when the host regains control within that budget.

**Example: stop an infinite loop.**

```js
// Bound a loop even if the guest never awaits a tool.
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

await using os = await Os.create({
  limits: { fuel: 1_000_000, memoryBytes: 8 << 20 },
  programs: [javascript()],
})
const result = await os.js.exec({
  limits: { fuel: 21_000 },
  source: 'for (;;) {}',
})
if (result.status === 'limited') console.log(result.limit)
```

```zig
// Lower the ceiling for this request only.
var result = try os.js.exec(.{
    .source = "for (;;) {}", .limits = .{ .fuel = 21_000 },
});
defer result.deinit();
std.debug.assert(result.status.limited == .fuel);
```

```rust
// Lower the ceiling for this request only.
let result = os.js.exec(os::Exec {
    limits: os::Limits { fuel: Some(21_000), memory_bytes: None },
    source: "for (;;) {}", ..Default::default()
}).await?;
assert_eq!(result.status, os::Outcome::Limited(os::Limit::Fuel));
```

The run stops at its own ceiling of 21,000 units and reports `fuel`.

> **Restore**
>
> A lower ceiling counts past work. The [fuel research](https://github.com/wevm/zembed/tree/f602298/specs/javascript/032-sandbox/research) explains the arithmetic.
