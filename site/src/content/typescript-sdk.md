# TypeScript SDK

The TypeScript SDK runs Zembed on WebAssembly with no package dependencies.

|Entrypoint|Exports|
|---|---|
|`zembed`|`Runtime`, with JavaScript and the filesystem installed by default, and `Errors`|
|`zembed/lite`|The same `Runtime`, which installs only the tools passed in|
|`zembed/tools`|`javascript()`, `fs()`, `sh()`, `python()`, `network()` and `tool()`|
|`zembed/stores`|`memory()` and `sqlite()`|

**One module per tool set.** A runtime loads only the module its tools select, and compiles it once per process. `-intl` adds about 7 MB, `-sh` the shell and `-py` Python. `Runtime.prefetch({ tools })` compiles it ahead of `create`.

**Example: pass a compiled module.** A host without `node:fs` or `fetch` compiles the module itself and passes it in.

```ts
// Compile the module once, then pass it to each runtime.
import { readFile } from 'node:fs/promises'
import { Runtime } from 'zembed/lite'
import { javascript } from 'zembed/tools'

// [!code highlight:5]
const module = await WebAssembly.compile(
  await readFile(
    new URL(import.meta.resolve('zembed/zembed-core.wasm')),
  ),
)

await using runtime = await Runtime.create({
  tools: [javascript({ module })], // [!code highlight]
})
const result = await runtime.js.exec(`
  const prices: number[] = [12, 30]
  text(prices[0] + prices[1])
`)

console.log(result.output, runtime.capabilities.permissions)
// [{ text: '42', type: 'text' }] undefined
```

The run prints `42`. The lite runtime has no filesystem, so `permissions` is `undefined`.

**Example: collect an edit for review.** A [read-only mount](#backends) keeps the original intact and records the edit.

```ts
// Collect the edited paths and the version they came from.
import { Runtime } from 'zembed'
import { fs } from 'zembed/tools'

const contents = new TextEncoder().encode('Prices\n')
await using runtime = await Runtime.create({
  tools: [
    fs({
      mounts: {
        '/repo': {
          list: () => [{ name: 'README.md', type: 'file' }],
          read: () => contents,
          stat: (path) =>
            path === '/'
              ? { size: 0, type: 'directory' }
              : { size: contents.length, type: 'file' },
          version: 'c0ffee',
        },
      },
    }),
  ],
})

await runtime.fs.appendFile('/repo/README.md', 'Total: 42\n')
const changes = await runtime.fs.changes('/repo') // [!code highlight]
console.log(Object.keys(changes.files), changes.version)
// [ '/README.md' ] c0ffee
```

The review covers only `README.md` at `c0ffee`.

> **Same engine**
>
> The WebAssembly module and the native SDKs run the same engine, so a [snapshot](#snapshots) moves between them.
