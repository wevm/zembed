# Answering the original call

Restore the saved bytes. The waiting cell lists its outstanding calls without emitting them again as new events. Verify the operation and match the answer to the original ID.

```js
// Supply the answer to the original call.
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

await using os = await Os.create({ programs: [javascript()] })
const original = os.js.spawn({ source: `text(await tools.lookup('Ada'))` })
const snapshot = (() => {
  try {
    return original.snapshot()
  } finally {
    original.close()
  }
})()
const resumed = os.js.restore({ snapshot })
try {
  const call = resumed.state.pending[0]
  if (call?.type !== 'tool' ||
      call.name !== 'lookup' || call.input !== 'Ada')
    throw Error('Expected lookup')
  const state = resumed.resolve({
    id: call.id, value: 42,
  })
  console.log(state.status, state.events)
} finally {
  resumed.close()
}
```

The cell emits `42` and stops with `done`. An application may instead reach another wait or pause. Follow the [state table](#states) until a terminal status arrives.

Restoring a paused cell can yield empty `events` and `pending` arrays. Call `proceed()` to resume computation. A later wait can reveal an outstanding call from before the pause.

> **Fresh grants**
>
> Supply the required workspace and network grants again at restore. The snapshot does not authorize host access.
