# Selecting a library

The library determines which APIs exist. Choose the smallest one that covers the script. The runtime cannot switch libraries between cells.

|Library|What the cell can use|
|---|---|
|`esnext`|The default JavaScript environment and cell globals.|
|`web`|The default environment plus Web APIs such as `TextEncoder`.|
|`node`|The Web environment plus a subset of Node modules and a synthetic process environment.|

```js
// Select the Web library without network grants.
const web = await Runtime.create({ lib: ['web'] })
const encoded = await web.run({
  source: `text(new TextEncoder().encode('A')[0])`,
})
console.log(encoded.output)
```

The example prints `65`, the first byte of the UTF-8 encoding of `A`. The same guest code can run in a Node image. Do not assume every Node package or platform API exists there.

> **Bundlers**
>
> The package ships three library variants, each with JavaScript and TypeScript builds. Supply a compiled `WebAssembly.Module` as `module` when the host handles loading.
