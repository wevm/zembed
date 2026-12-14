# Carrying named values between turns

Seed a session with JSON values in `stored`. Guest code reads a copy with `load` and records a change with `store`. A missing key returns `undefined`.

`result.stored` contains only the last write to each key in the current turn. Merge these writes into the application store to retain untouched keys.

**Example: update a file count.**

```js
// Change one key and keep another untouched.
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

await using os = await Os.create({ programs: [javascript()] })
const session = os.js.session.create({
  stored: { count: 41, unit: 'files' },
})
try {
  const first = await session.exec({
    source: `store('count', load('count') + 1)`,
  })
  console.log(first.stored)
  const next = await session.exec({
    source: `text([load('count'), load('unit')])`,
  })
  console.log(next.output, next.stored)
} finally {
  session.close()
}
```

The first result contains only `count: 42`. The next turn emits `[42,"files"]` and reports no writes. Replacing everything with `first.stored` would lose `unit`.

> **Capacity**
>
> Set `storageBytes` at creation or on a standalone cell. The default reserves 1 MiB for writes. A [snapshot](#snapshots) also keeps the computation itself.
