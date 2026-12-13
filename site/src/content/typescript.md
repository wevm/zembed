# Running TypeScript source

The language of the host does not select the language of the script. Enable TypeScript support at runtime creation and set `language` to `ts` on each typed source.

```js
// Enable the TypeScript parser for this cell.
const typed = await Runtime.create({
  typescript: true,
})
const answer = await typed.run({
  language: 'ts',
  source: `const n: number = 21; text(n * 2)`,
})
console.log(answer.output)
```

The parser erases the type annotation. The cell runs the multiplication and emits `42`. Run a separate type checker when the application needs static diagnostics.

> **Default syntax**
>
> A start without `language` uses JavaScript. If the runtime lacks the requested parser, the SDK reports `unsupported-language`.
