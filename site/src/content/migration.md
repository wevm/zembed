# Migrate from Os

Replace `Os` with `Sandbox` in TypeScript, Zig and Rust. In Rust, import the `sandbox` module instead of `os`. Keep `zembed/lite` for an exact tool list.

**Finish pending cells on the old build.** The guest image changed. The new build rejects an old cell snapshot with `invalid-snapshot`. Keep the original build available to settle outstanding calls. Never rerun a call just because restore failed.

|Before|Now|
|---|---|
|`js.exec({ source, limits })`|Use `js.exec(source, { limits })`. Omit the second argument for defaults. Apply the same change to `spawn` and sessions.|
|Zig `.spawn(.{ .source = source })`|Use `.spawn(source, .{})` or `.exec(source, .{})`.|
|Rust `js.exec(sandbox::Exec::from(source).fuel(n))`|Use `js.exec_with(source, sandbox::Exec::default().fuel(n))`. Use `spawn_with` for manual options.|
|Handlers in `javascript` under `tools`|Register `tool({ name: 'market', actions: { price: () => 21 } })` from `zembed/tools` beside JavaScript.|
|Automatic guest call `tools.price()`|Call `await sandbox.market.price()` in a script and on the host.|
|Scope by tool name|Pass `tools: ['js', 'market']`. Split actions into separate tools when their grants differ.|
|Inspect `capabilities.hostTools`|Inspect `capabilities.tools` for custom tools and `capabilities.languages` for interpreters.|

Replace `zembed/programs` with `zembed/tools`. Pass registrations to `Sandbox.create({ tools })` and names to `scope({ tools })`. In a manual cell, the guest expression `tools.price()` still creates a [pending request](#states) for the host to settle.

Fresh runs now accept erasable TypeScript by default. Register `javascript({ typescript: false })` for JavaScript alone. Manual cells and session turns still need `language: 'ts'` for typed source.

> **Check file access**
>
> The default guest can read and write private text files. A view with only `js` excludes `fs`. Keep external grants on the JavaScript tool’s `sandbox` option.
