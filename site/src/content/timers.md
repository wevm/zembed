# Waiting for a timer

A timer alone does not keep a cell alive. Await a promise that the callback resolves when later statements depend on it.

```js
// Keep the cell alive until the timer fires.
const timed = await runtime.run({
  source: `
    await new Promise(r => setTimeout(r, 1))
    text('ready')
  `,
})
console.log(timed.output)
```

`run` schedules the callback and delivers the result. A manual host schedules each pending timer itself. At the deadline, resolve the pending call with `null`. Cancel the scheduled work if `timer-cleared` arrives first.

> **Two identifiers**
>
> Inside the guest, pass the handle from `setTimeout` to `clearTimeout`. Outside the guest, use the call ID from the timer event.
