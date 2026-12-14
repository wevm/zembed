# Setting limits

Set per-run ceilings on the machine. Lower either ceiling on a view or for one request. Fuel counts interpreter work, including setup. It does not measure elapsed time or charge for a slow host tool.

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

This prints `fuel`. Fresh runs take an exact positive integer. The OS defaults to 10 billion fuel units and 64 MiB of guest heap. The minimum OS heap is 2 MiB. Both defaults also serve as upper bounds.

Manual cells and sessions require at least 20,000 fuel. They round the ceiling down to whole 10,000-unit intervals. A positive `maxChecks` adds that many intervals to the first one. A [slice](#slices) controls when the host regains control within that budget.

> **Restore**
>
> A lower ceiling counts past work. After 60 units spent, a new cap of 70 leaves 10. The [fuel research](https://github.com/wevm/zembed/tree/f602298/specs/javascript/032-sandbox/research) explains the arithmetic.
