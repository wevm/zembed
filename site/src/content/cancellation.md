# Cancelling a run

Tie a request’s lifetime to an `AbortSignal`. The driver checks it before execution, between slices and during tool waits. Other requests on the machine continue.

Use `AbortSignal.timeout` to set a deadline in milliseconds. Cancellation cannot undo a completed write.

Use `await os.close()` to stop all active runs and invalidate every view, session and cell. Closing twice is safe. `await using` calls it automatically.

**Example: cancel one run and reuse the machine.**

```js
// Stop one computation and reuse its machine.
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

await using os = await Os.create({ programs: [javascript()] })
const stop = new AbortController()
const run = os.js.exec({
  signal: stop.signal,
  source: 'for (;;) {}',
})
stop.abort()
console.log((await run).status)
console.log((await os.js.exec({ source: 'text(1)' })).status)
```

The first receipt reports `cancelled`. The second reports `exited`.

> **Session turns**
>
> Unlike a fresh run, a cancelled `session.exec` rejects with the abort reason. Restore a checkpoint before continuing an interrupted turn.
