# Running TypeScript source

Select the typed image when installing JavaScript. Choose `language: 'ts'` for each typed turn or manual cell. A later JavaScript turn can use the same functions.

The parser erases annotations. Run a separate type checker for static diagnostics. For a single typed module, use `os.js.spawn` with the same language option.

**Example: share a function across languages.**

```js
// Define a typed function and call it from JavaScript.
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

await using os = await Os.create({
  programs: [javascript({ typescript: true })],
})
const session = os.js.session.create()
try {
  await session.exec({
    language: 'ts',
    source: 'globalThis.total = (n: number) => n * 21',
  })
  console.log((await session.exec({ source: 'text(total(2))' })).output)
} finally {
  session.close()
}
```

The second turn calls `total(2)` and emits `42`.

> **Syntax selection**
>
> Fresh `os.js.exec` accepts JavaScript source only. A request for TypeScript on an untyped cell image raises `unsupported-language`.
