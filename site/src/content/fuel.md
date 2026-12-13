# Setting a total budget

`slice` determines when the worker returns control. `maxChecks` limits the total work across all slices, waits and restores. A smaller slice does not buy a larger total budget.

|TypeScript option|Default and meaning|
|---|---|
|`memoryBytes`|64 MiB of guest heap. The minimum is 1 MiB.|
|`maxChecks`|1,000,000 checks. Zero means unlimited.|
|`slice`|Zero disables slice pauses for `start`. For `run`, zero selects 10,000 fuel units per slice.|

```js
// Exercise the total budget, not the slice.
const limited = await runtime.run({
  limits: { maxChecks: 1 },
  source: 'for (;;) {}',
})
if (limited.status === 'failed')
  console.log(limited.error.message)
```

The cell fails with `the cell ran past its step budget`. A check is not a millisecond. Time spent waiting for a host operation needs a separate deadline.

> **Set a ceiling**
>
> A run inherits omitted limit fields. It cannot raise a finite runtime ceiling for memory or checks. A tighter restore budget counts work already spent.
