# Saving a computation

Start a script that asks the host for a lookup. At the wait, inspect the request and copy the cell into a byte array. No lookup handler runs automatically in this example.

```js
// Save the cell before the lookup returns.
const cell = runtime.start({
  source: `text(await tools.lookup('Ada'))`,
})
const snapshot = (() => {
  try {
    if (cell.state.status !== 'waiting')
      throw Error('Expected a wait')
    console.log(cell.state.pending)
    return cell.snapshot()
  } finally {
    cell.close()
  }
})()
```

The pending call names `lookup` and carries the input `Ada`. The snapshot retains the promise, variables, stack and remaining budget. Closing the original cell does not invalidate the copy.

> **Checkpoint**
>
> Take a snapshot only at `paused` or `waiting`. Use `Uint8Array` bytes directly in a binary store. Keep host-side records with them.
