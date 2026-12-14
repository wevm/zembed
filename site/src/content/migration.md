# Migrate from Os

Replace `Os` with `Sandbox` in TypeScript, Zig and Rust. In Rust, import the `sandbox` module instead of `os`. Keep `zembed/lite` for an exact program list.

**Finish pending cells on the old build.** The guest image changed. The new build rejects an old cell snapshot with `invalid-snapshot`. Keep the original build available to settle outstanding calls. Never rerun a call just because restore failed.

|Before|Now|
|---|---|
|Handlers in `javascript` under `tools`|Register `program({ name: 'market', actions: { price: () => 21 } })` from `zembed/programs` beside JavaScript.|
|Automatic guest call `tools.price()`|Call `await sandbox.market.price()` from the host or guest.|
|Scope by tool name|Pass `programs: ['js', 'market']`. Split actions into separate programs when their grants differ.|
|Inspect `capabilities.hostTools`|Inspect `capabilities.programs` for custom programs and `capabilities.languages` for interpreters.|

Keep `tools` for [manual settlement](#states). Fresh runs now accept erasable TypeScript by default. Register `javascript({ typescript: false })` for JavaScript alone. Manual cells and session turns still need `language: 'ts'` for typed source.

> **Check file access**
>
> The default guest can read and write private text files. A view with only `js` excludes `fs`. Keep external grants on the JavaScript program’s `sandbox` option.
