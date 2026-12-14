# Supplying time and randomness

The Web and Node images accept `sandbox.clock` with `wall()` and `monotonic()` callbacks that return milliseconds. Use wall time for dates and monotonic time for elapsed intervals.

Supply `sandbox.random.number()` for numeric draws and `sandbox.random.bytes(length)` for byte requests. Keep the sources separate. A numeric generator is not a substitute for cryptographic bytes.

For repeatable recovery, keep the sequence of observations with the application journal. Resume from the matching position. A snapshot cannot rewind an external clock or provider.

**Example: compare the clocks of a fresh run and a manual cell.**

```js
// Compare a fresh run with a cell on a recorded clock.
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

await using os = await Os.create({
  programs: [javascript({
    lib: ['node'],
    sandbox: { clock: { wall: () => 111, monotonic: () => 22 } },
  })],
})
const source = 'text([Date.now(), performance.now()])'
console.log((await os.js.exec({ source })).output)
const cell = os.js.spawn({ source })
try {
  console.log(cell.state.events)
} finally {
  cell.close()
}
```

The fresh run emits `[0,0]`. The manual cell emits `[111,22]`. A session also inherits the registered clock.

> **Scope**
>
> A narrower set of access grants does not replace the runtime’s clock or random callbacks. Keep a provider’s journal scoped to the run.
