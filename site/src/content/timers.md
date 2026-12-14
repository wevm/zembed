# Waiting for a timer

Use a session for timers. A fresh `os.js.exec` denies timer requests. A timer alone does not keep a cell alive. Await a promise that the callback resolves when later statements depend on it.

```js
// Keep the cell alive until the timer fires.
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

await using os = await Os.create({ programs: [javascript()] })
const session = os.js.session.create()
try {
  const timed = await session.exec({
    source: `
      await new Promise(r => setTimeout(r, 1))
      text('ready')
    `,
  })
  console.log(timed.output)
} finally {
  session.close()
}
```

The driver schedules the callback and the guest emits `ready`. A manual host schedules each pending timer itself. At the deadline, resolve the pending call with `null`. Cancel the scheduled work if `timer-cleared` arrives first.

> **Two identifiers**
>
> Inside the guest, pass the handle from `setTimeout` to `clearTimeout`. Outside the guest, use the call ID from the timer event.
