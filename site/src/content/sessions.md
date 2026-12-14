# Keeping a session across turns

Use a session when an agent defines a function in one turn and calls it in another. A session keeps one JavaScript environment, or realm. Each turn has its own output and budget.

```js
// Save a function and the variable it captures.
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

await using os = await Os.create({ programs: [javascript()] })
const session = os.js.session.create()
const snapshot = await (async () => {
  try {
    const first = await session.exec({
      source: 'let n = 41; globalThis.next = () => ++n',
    })
    if (first.status === 'failed') throw Error(first.error.message)
    return session.snapshot()
  } finally {
    session.close()
  }
})()
const resumed = os.js.session.restore({ snapshot })
try {
  console.log((await resumed.exec({ source: 'text(next())' })).output)
} finally {
  resumed.close()
}
```

The new session emits `42`. The checkpoint preserves the closure and its variable together. Save the session while idle, paused or waiting. For a suspended turn, resume `resumed.current` before starting another. An idle session has no current cell.

Run one turn at a time. A second turn fails with `busy`. Ordinary guest errors can leave the realm usable. After fuel exhaustion, cancellation or abandonment of a pending turn, return to a trusted checkpoint.

> **Object identity**
>
> Two variables may refer to one object. The [checkpoint research](https://github.com/wevm/zembed/tree/f602298/specs/javascript/018-cells/research) shows why saving each variable as separate JSON would change the answer.
