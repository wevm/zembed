# Answering the original call

Restore the saved bytes. The waiting cell lists its outstanding calls without emitting them again as new events. Verify the operation and match the answer to the original ID.

```js
// Supply the answer to the original call.
const resumed = runtime.restore({ snapshot })
try {
  const call = resumed.state.pending[0]
  if (call?.type !== 'tool' ||
      call.name !== 'lookup')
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
