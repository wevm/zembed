# Pausing inside a loop

A long loop can run without a single `await`. A positive `slice` lets the host take control between instructions. The next slice resumes with the same loop counter and accumulator.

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
> The loop in the host drives a finite example immediately. In a service, schedule the next slice separately when other cells need time.
