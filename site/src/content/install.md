# Getting started

Create a machine, install JavaScript and run a module inside it. The TypeScript SDK includes the interpreter as WebAssembly, so the machine runs inside the application without a separate process.

```sh
# Install with Node.js 24 or later.
npm install zembed@0.7.4
```

Save this example as `main.mjs` and run `node main.mjs`.

```js
// Run JavaScript without granting access to host tools.
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

await using os = await Os.create({ programs: [javascript()] })
const result = await os.js.exec({ source: 'text(6 * 7)' })
console.log(result.status, result.output)
```

Only the code in `source` runs inside the machine. The guest calls `text` to send output to the host. Node prints `exited` and one text item containing `42`.

Each `os.js.exec` starts with fresh globals. Use a [session](#sessions) to keep state across runs or register a [host tool](#tools) to let the guest call the application. `await using` closes the machine when the host module ends.

> **Native hosts**
>
> Use the [Zig](#zig) or [Rust](#rust) SDK for native applications. The [cell process](#cli) accepts commands over standard input.
