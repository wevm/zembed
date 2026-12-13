# Carrying data between cells

Use `stored` to supply named JSON values. Inside the cell, `load` returns a fresh copy or `undefined` for a missing key. Use `store` to write a change back.

```js
// Seed a value, then carry its update forward.
const first = await runtime.run({
  stored: { count: 41 },
  source: `store('count', load('count') + 1)`,
})
const next = await runtime.run({
  stored: first.stored,
  source: `text(load('count'))`,
})
console.log(next.output)
```

The second cell emits `42` because the host passes the first result into the next run. Reusing a runtime alone does not transfer the values.

For durable storage, persist `result.stored` in the application. Decide whether to commit writes from a failed run. A [snapshot](#snapshots) serves a different purpose: it continues the same computation.

> **Capacity**
>
> The TypeScript start option `storageBytes` defaults to 1 MiB of room for writes. Each write consumes room, including a replacement of an existing key.
