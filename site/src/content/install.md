# Getting started

Suppose an agent needs a quote for two seats. It can ask for the unit price and calculate the total itself. The application keeps the price list and decides which lookups to allow.

Install the TypeScript SDK with Node.js 24 or later. It includes the JavaScript interpreter as WebAssembly.

```sh
# Install the SDK beside the example.
npm install zembed@0.7.4
```

Save this example as `quote.mjs` and run `node quote.mjs`. Each JavaScript example in this manual runs on its own.

```js
// Give the agent one price lookup.
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

await using os = await Os.create({
  programs: [javascript({ tools: { price: () => 21 } })],
})
const result = await os.js.exec({
  source: 'text(2 * await tools.price())',
})
console.log(result.status, result.output)
```

The process prints `exited` and one text item containing `42`. Only the code inside `source` runs on the embedded machine. The host runs `price` and receives the output from `text`.

`Os.create` returns the machine’s owner. `await using` closes it when the module ends. In a service, keep the owner alive and give each request a [narrower view](#permissions).

> **Native hosts**
>
> The same quote runs in [Zig](#zig) and [Rust](#rust). Use the [cell process](#cli) to drive JavaScript over standard input instead.
