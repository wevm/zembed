# Pausing inside a loop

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

The first stop is `paused`. The final stop is `done` and the text is `50005000`, the sum of the integers from 1 through 10,000. An interactive scheduler can enqueue another worker between calls to `proceed`.

> **Scheduling**
>
> Scheduling each slice separately lets the host share execution time across cells.
