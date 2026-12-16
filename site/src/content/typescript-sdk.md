# TypeScript SDK

The TypeScript SDK runs the sandbox on WebAssembly. It has no runtime dependencies and needs Node.js 23.6 or later, or another runtime with WebAssembly and `fetch`.

|Entrypoint|Exports|
|---|---|
|`zembed`|`Sandbox`, with JavaScript and the filesystem installed by default, and `Errors`|
|`zembed/lite`|The same `Sandbox`, which installs only the tools passed in|
|`zembed/tools`|`javascript()`, `fs()` and `tool()`|
|`zembed/stores`|`memory()` and `sqlite()`|

**WebAssembly modules.** The package ships one module per library and syntax, and loads only the one a sandbox needs. `javascript()` picks `zembed-cell.wasm`, `zembed-cell-web.wasm` or `zembed-cell-node.wasm` from `lib`.

A `-ts` suffix adds the TypeScript parser, and the default `typescript: true` selects it. `esnext.intl` or `esnext.temporal` selects an `-intl-ts` module of about 7 MB. `fs()` alone uses `zembed-fs.wasm`, and a store uses `zembed-store.wasm`. `sh()` uses `zembed-sh.wasm`, which carries the volume, the shell and its utilities.

**Runtimes without a filesystem.** The SDK reads each module relative to `import.meta.url`, through `node:fs` when available and `fetch` otherwise. A runtime that has neither passes a compiled module instead: `javascript({ module })` or `fs({ module })`.

A bundler that imports `.wasm` files as `WebAssembly.Module`, such as Wrangler, passes the import directly. Only bundled modules accept TypeScript by default, so a supplied `-ts` module also needs `typescript: true`.

**Example: pass a compiled module.** The host compiles the typed default module once and reuses it for every sandbox. The script carries a type annotation, which the `-ts` module parses.

```ts
// Compile the module once, then pass it to each sandbox.
import { readFile } from 'node:fs/promises'
import { Sandbox } from 'zembed/lite'
import { javascript } from 'zembed/tools'

// [!code highlight:5]
const module = await WebAssembly.compile(
  await readFile(
    new URL(import.meta.resolve('zembed/zembed-cell-ts.wasm')),
  ),
)

await using sandbox = await Sandbox.create({
  tools: [javascript({ module, typescript: true })], // [!code highlight]
})
const result = await sandbox.js.exec(`
  const prices: number[] = [12, 30]
  text(prices[0] + prices[1])
`)

console.log(result.output, sandbox.capabilities.permissions)
// [{ text: '42', type: 'text' }] undefined
```

The run prints `42`. The lite sandbox has no filesystem, so `permissions` is `undefined`.

**Releases.** Each verified push to `main` publishes the TypeScript, Zig and Rust SDKs together. The Swift package builds from the same commit. The [changelog](https://github.com/wevm/zembed/blob/main/CHANGELOG.md) lists each change with an example.

> **Same engine**
>
> The WebAssembly module and the native SDKs run the same engine, so a [snapshot](#snapshots) moves between them.
