# Calling a host tool

Register a function under the name the guest will call. The function accepts one JSON value and returns a JSON value or a promise. Validate the argument before acting on it.

The handler’s second argument carries the cell-local `id` and an abort `signal`. Pass the signal to downstream requests. Keep credentials and account identity in the handler’s closure.

If a handler throws or rejects, the guest can catch `Tool failed`. The original host exception stays private. A call to an ungranted name instead ends a fresh run with `permission-denied`.

**Example: extract failing files from a build log.**

```js
// Expose the current build log and return only failing files.
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

await using os = await Os.create({
  programs: [javascript({
    tools: {
      log(build) {
        if (build !== 'current') throw Error('Unknown build')
        return ['a.ts: error', 'b.ts: ok', 'a.ts: error']
      },
    },
  })],
})
const result = await os.js.exec({
  source: `
    const log = await tools.log('current')
    const errors = log.filter(line => line.endsWith(': error'))
    text([...new Set(errors.map(line => line.split(':')[0]))])
  `,
})
console.log(result.output)
```

The guest reads three lines and emits `["a.ts"]` once.

> **Concurrent calls**
>
> A guest can issue several calls with `Promise.all`. The fresh-run driver checks the whole batch before dispatch. A denied sibling prevents that batch from starting.
