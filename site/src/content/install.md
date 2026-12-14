# Getting started

The application that runs an agent is its **harness**. The harness calls `Os.create` to create a machine inside the application. It chooses the programs, connects them to host tools and sets limits on memory and computation.

One machine can serve many tasks. The harness keeps the [owner](#os) and gives each task a [view](#permissions) of the machine. A view can remove tools or lower limits. It cannot grant access the owner withheld.

**Example: limit one task.** This machine runs [JavaScript](#cells) without host tools. Each run can use up to 8 MiB of guest memory. One task gets a tenth of the usual computation budget.

```sh
# Install the TypeScript SDK with Node.js 24 or later.
npm install zembed@0.7.4
```

Save this example as `main.mjs` and run `node main.mjs`.

```js
// Set the machine's policy, then narrow it for one task.
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

await using os = await Os.create({
  limits: { fuel: 1_000_000, memoryBytes: 8 << 20 },
  programs: [javascript()],
})
const task = os.scope({ limits: { fuel: 100_000 } })
const result = await task.js.exec({ source: 'text(6 * 7)' })
console.log(result.status, result.output)
```

The OS measures computation in [fuel](#fuel). This task can spend 100,000 units per run. Other tasks retain the machine’s original budget. The run returns a [receipt](#errors) with status `exited` and one text item containing `42`.

When the example ends, `await using` closes the machine and invalidates its views.

> **Host and program**
>
> The host language and the installed program are independent choices. The [Zig](#zig), [Rust](#rust) and TypeScript SDKs can all run the same JavaScript source.
