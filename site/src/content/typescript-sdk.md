# TypeScript SDK

The TypeScript SDK runs the sandbox on WebAssembly. It has no runtime dependencies and needs Node.js 23.6 or later, or another runtime with WebAssembly and `fetch`.

|Entrypoint|Exports|
|---|---|
|`zembed`|`Sandbox`, with JavaScript and the filesystem installed by default, and `Errors`|
|`zembed/lite`|The same `Sandbox`, which installs only the tools passed in|
|`zembed/tools`|`javascript()`, `fs()` and `tool()`|
|`zembed/stores`|`memory()` and `sqlite()`|

**WebAssembly modules.** The package ships the sandbox core that the Rust and Swift SDKs link, one module per library, Intl choice and interpreter choice. A sandbox loads only the module its tools select, on demand. `javascript()` picks `zembed-core.wasm`, `zembed-core-web.wasm` or `zembed-core-node.wasm` from `lib`.

Every module parses TypeScript. `esnext.intl` or `esnext.temporal` adds `-intl`, a module of about 7 MB. `sh()` adds `-sh`, which carries the shell and its utilities. `python()` adds `-py`, which carries Python beside the shell. Each module compiles once per process. `Sandbox.prefetch({ tools })` compiles the one that `create` with the same tools loads, ahead of the first sandbox.

**Runtimes without a filesystem.** The SDK reads each module relative to `import.meta.url`, through `node:fs` when available and `fetch` otherwise. A runtime that has neither passes a compiled module instead: `javascript({ module })` or `fs({ module })`.

A bundler that imports `.wasm` files as `WebAssembly.Module`, such as Wrangler, passes the import directly.

**Example: pass a compiled module.** The host compiles the default module once and reuses it for every sandbox. The script carries a type annotation, which the module parses.

```ts
// Compile the module once, then pass it to each sandbox.
import { readFile } from 'node:fs/promises'
import { Sandbox } from 'zembed/lite'
import { javascript } from 'zembed/tools'

// [!code highlight:5]
const module = await WebAssembly.compile(
  await readFile(
    new URL(import.meta.resolve('zembed/zembed-core.wasm')),
  ),
)

await using sandbox = await Sandbox.create({
  tools: [javascript({ module })], // [!code highlight]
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
