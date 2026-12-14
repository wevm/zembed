# Selecting a library

Choose the smallest library that covers the script when registering JavaScript. A library supplies APIs. Host grants determine which external resources those APIs may reach.

|Library|What the cell can use|
|---|---|
|`esnext`|The default JavaScript environment and cell globals.|
|`web`|The default environment plus Web APIs such as `TextEncoder`.|
|`node`|The Web environment plus a subset of Node modules and a synthetic process environment.|

**Example: encode text without network access.**

```js
// Select the Web library without network grants.
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

await using os = await Os.create({
  programs: [javascript({ lib: ['web'] })],
})
const encoded = await os.js.exec({
  source: `text(new TextEncoder().encode('A')[0])`,
})
console.log(encoded.output)
```

The example prints `65`, the first byte of the UTF-8 encoding of `A`. The same guest code can run in a Node image. Do not assume every Node package or platform API exists there.

> **Bundlers**
>
> The package ships three library variants, each with JavaScript and TypeScript builds. Supply a compiled `WebAssembly.Module` as `module` when the host handles loading.
