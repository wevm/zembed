# Returning a tool error

Use `reject` to send a deliberate error message to a waiting guest. The guest can catch the resulting exception just like a rejected JavaScript promise.

Pass only messages the script may read. An uncaught rejection can fail the cell.

**Example: handle a refused lookup.**

```js
// Let the guest recover from a refused call.
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

await using os = await Os.create({ programs: [javascript()] })
const request = os.js.spawn({
  source: `
    try { await tools.lookup('Ada') }
    catch (err) { text(err.message) }
  `,
})
try {
  const call = request.state.pending[0]
  if (call?.type !== 'tool') throw Error()
  const state = request.reject({
    id: call.id, message: 'Unavailable',
  })
  console.log(state.events)
} finally {
  request.close()
}
```

The guest catches the error, emits `Unavailable` and completes.

> **Arguments**
>
> A call with no argument sets `omitted` to true. A call with an explicit `null` has a null input without that flag. Inspect the manual call record when the distinction matters.
