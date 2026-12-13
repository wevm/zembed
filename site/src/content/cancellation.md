# Stopping an automatic run

Pass an `AbortSignal` to `run`. The driver checks cancellation between slices and while it waits for host work. It also signals outstanding tool handlers.

```js
// Stop a run from the host.
const stop = new AbortController()
const run = runtime.run({
  signal: stop.signal,
  source: 'for (;;) {}',
})
stop.abort(Error('Stopped'))
try { await run } catch (err) {
  if (err !== stop.signal.reason) throw err
  console.log(err.message)
}
```

This example prints `Stopped`. Cancellation rejects the host promise with the abort reason. A guest failure instead returns a result with `status: 'failed'`.

> **External work**
>
> Pass the handler’s signal to cancellable operations. Stopping the cell cannot undo a completed write.
