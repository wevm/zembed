# Driving a cell one stop at a time

`os.js.spawn` starts a standalone cell. `session.spawn` starts a turn in an existing realm. Both return a live cell synchronously. Inspect `cell.state` after every operation.

|Status|Next action|
|---|---|
|paused|Call `proceed()` for another slice or take a snapshot.|
|waiting|Read `pending`. Resolve or reject one outstanding operation, or take a snapshot.|
|done|Consume the final events and close the cell.|
|failed|Read `error.message` and the optional stack. Close the cell.|

`events` describes the new effects at this stop. `pending` describes work still outstanding at a wait. An older call can remain pending without appearing in the latest events.

A pause carries no report. Continue to the next wait before deciding that an earlier pending call disappeared. Always close manual cells, including on error.

**Example: answer an approval request in a session.**

```js
// Resume an approval inside a session, then start a new turn.
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

await using os = await Os.create({ programs: [javascript()] })
const session = os.js.session.create()
try {
  const turn = session.spawn({
    source: 'globalThis.approved = await tools.approve(42)',
  })
  try {
    const call = turn.state.pending[0]
    if (call?.type !== 'tool' || call.name !== 'approve')
      throw Error('Expected approval')
    const end = turn.resolve({ id: call.id, value: call.input === 42 })
    if (end.status !== 'done') throw Error(end.status)
  } finally {
    turn.close()
  }
  console.log((await session.exec({ source: 'text(approved)' })).output)
} finally {
  session.close()
}
```

The next turn emits `true`. The manual host answered the call directly. No registered handler ran. For a decision that outlives the worker, save `session.snapshot()` at the wait and answer through the restored session’s `current` cell.

> **Ownership**
>
> `close()` releases the cell. Repeated closes have no effect. Closing an unfinished session turn discards the session. Save a session checkpoint first.
