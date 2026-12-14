# JavaScript

Install `javascript()` to run modules through `os.js`. The program supplies the interpreter, [libraries](#libraries) and [host tools](#tools). It also supports [TypeScript](#typescript) syntax for manual cells and session turns.

A cell holds one execution of a module. Each call to `os.js.exec` creates a fresh cell, runs it to completion and releases it.

```js
// Check which state crosses a run boundary.
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

await using os = await Os.create({ programs: [javascript()] })
await os.js.exec({ source: 'globalThis.count = 2' })
const next = await os.js.exec({
  source: 'text([typeof count, Date.now()])',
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
