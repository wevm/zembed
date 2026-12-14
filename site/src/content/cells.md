# Programs and runs

A program supplies an interpreter. A cell holds one execution of a module. Installing JavaScript once lets the host run many independent modules without reinstalling their tools.

```js
// Check which state crosses a run boundary.
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

await using os = await Os.create({ programs: [javascript()] })
await os.js.exec({ source: 'globalThis.seats = 2' })
const next = await os.js.exec({
  source: 'text([typeof seats, Date.now()])',
})
console.log(next.output)
```

The second module emits `["undefined",0]`. Each fresh run starts with clean globals, zero clocks and the same random seed. Never use that seed for secrets. A module may use top-level `await`. Call `text` or `image` to return output.

|Use case|Entry point|Host receives|
|---|---|---|
|Independent request|`os.js.exec`|A terminal [receipt](#errors).|
|Related turns|`session.exec`|Output, writes and any guest error.|
|Approval or custom scheduling|`os.js.spawn`|A live cell at its first stop.|
|Pause within a conversation|`session.spawn`|A live turn inside the session.|

> **Ownership**
>
> A view exposes only fresh runs and further scopes. Keep the owner for sessions, manual cells, restore and shutdown.
