# The machine and its owner

The OS controls access, resource limits and shutdown. Each installed program defines how to run code. In `os.js.exec`, `os` owns the machine, `js` selects the JavaScript program and `exec` runs one module.

`Os.create` returns the owner. Keep it in the application and pass a [view](#permissions) to code that only needs to run a program. A view shares the machine’s lifetime. Closing the owner invalidates every view.

Only the owner can start a session, restore a checkpoint or shut down the machine. The `capabilities` property lists the languages and host tools available to an owner or view.

**Example: inspect a worker’s access.**

```js
// Inspect the machine before sharing it with a worker.
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

await using os = await Os.create({
  limits: { memoryBytes: 8 << 20 },
  programs: [javascript()],
})
const worker = os.scope({ limits: { fuel: 100_000 } })
console.log(worker.capabilities)
```

The worker reports `languages: ['js']` and `hostTools: []`. Each run inherits the machine’s 8 MiB heap ceiling and the worker’s 100,000 fuel limit.

> **Program configuration**
>
> Put machine limits on `Os.create`. Put tools, libraries and syntax options on [JavaScript](#cells). The SDK currently accepts one `javascript()` registration.
