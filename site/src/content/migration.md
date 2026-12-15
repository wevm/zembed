# Migrate from Os

This page lists the changes from the `Os` API to `Sandbox`. A harness built on `Os` can upgrade one call at a time with the table below.

Replace `Os` with `Sandbox` in TypeScript, Zig and Rust. In Rust, import the `sandbox` module instead of `os`. Replace `zembed/programs` with `zembed/tools`, and keep `zembed/lite` for an exact tool list.

**Finish pending cells on the old build.** The guest image changed, so the new build rejects an old cell snapshot with `invalid-snapshot`. Keep the original build available to settle outstanding calls. Never rerun a call just because restore failed.

|Before|Now|
|---|---|
|`js.exec({ source, limits })`|Use `js.exec(source, { limits })`. Omit the second argument for defaults. Apply the same change to `spawn` and sessions.|
|Zig `.spawn(.{ .source = source })`|Use `.spawn(source, .{})` or `.exec(source, .{})`.|
|Rust `js.exec(sandbox::Exec::from(source).fuel(n))`|Use `js.exec_with(source, sandbox::Exec::default().fuel(n))`. Use `spawn_with` for manual options.|
|Handlers in `javascript` under `tools`|Register `tool({ name: 'market', actions: { price: () => 21 } })` from `zembed/tools` beside JavaScript.|
|Automatic guest call `tools.price()`|Call `await sandbox.market.price()` in a script and on the host.|
|`programs` in `Sandbox.create` or `scope`|Pass registrations to `Sandbox.create({ tools })` and names to `scope({ tools: ['js', 'market'] })`. A leftover `programs` key throws `unsupported`.|
|Scope by action|Split actions into separate tools when their grants differ.|
|Inspect `capabilities.hostTools`|Inspect `capabilities.tools` for custom tools and `capabilities.languages` for interpreters.|
|`javascript({ sandbox: { clock, random } })`|Pass `clock` and `random` to `Sandbox.create`. Every run reads them, including fresh runs. Pass `random.bytes` beside `random.number`.|
|Zero clocks and a fixed seed in fresh runs|Fresh runs read the host clocks and entropy. Supply `clock` and `random` for replay.|
|Zig `JavaScriptSandbox.clock`, `.random`, `.bytes` and `Grants.clock`, `.random`, `.bytes`|Use `Sandbox.Create.clock` and `.random`. A scope cannot remove them.|
|Rust `JavaScriptSandbox::clock`, `random`, `bytes` and the matching `Grants` fields|Use `sandbox::Create { clock, random }` with `zembed::Clock` and `zembed::Random`.|
|`javascript({ sandbox: { env: ['HOME'] } })`, which copied host variables by name|Pass values to `Sandbox.create({ env: { HOME: '/home/agent' } })`. Narrow a view with `scope({ permissions: { env: ['HOME'] } })`. A session or manual cell can no longer narrow env.|
|Zig `JavaScriptSandbox.env` and `Grants.env`|Use `Sandbox.Create.env` and `Sandbox.Permissions.env`. `Capabilities.env` lists the kept names.|
|Rust `JavaScriptSandbox::env` and `Grants::env`|Use `sandbox::Create { env }` and `files::Permissions { env }`. `Capabilities::env` lists the kept names.|
|Interpolate JSON into cell source|Pass `js.spawn(source, { context })` or `js.exec(source, { context })`. Read `cell.context` after `import * as cell from 'zembed:cell'`.|
|Interpolate JSON or binary data into a guest child's source|Call `sandbox.js.exec(source, { context, bytes })` in the guest. The child reads `cell.context` and calls `cell.bytes.take(name)`.|
|Binary input through `javascript({ sandbox: { exchange } })`|Pass `js.spawn(source, { bytes: { input } })` or the same option to `js.exec`. Call `cell.bytes.take('input')` once for a `Uint8Array`.|
|Prefixed `text` output for progress or status|Call `cell.emit(name, data)`. Read `message` events from the cell state, `session.on('message')` or `onEvent`. `Result.output` keeps only text and images. A guest child's messages arrive in the same stream.|
|`javascript({ sandbox: { net: { allow } } })`|Pass `Sandbox.create({ permissions: { net: ['api.example.org'] } })`. Narrow a view with `scope({ permissions: { net } })`.|
|`permissions: {}` to deny all file access|Pass `{ read: [], write: [] }`. A value without `read` or `write` now leaves file roots unchanged.|
|Zig `Permissions.read` and `.write` as plain lists|They are optional. `Capabilities.permissions` is now `Sandbox.Roots`.|
|Rust `files::Permissions { read, write }` as `Vec`|Wrap them in `Some`. `Capabilities::permissions` is now `files::Roots`.|
|Zig `sdk.fs()`|Use `sdk.fs(.{})`. Pass `.backend` to keep files in [host storage](#backends).|
|`javascript({ sandbox: { fs, read, write, cwd } })` and its Zig and Rust `JavaScriptSandbox`|Register `fs({ backend, root })` for [host storage](#backends). Narrow roots with `scope({ permissions: { read, write } })`.|
|`__zembedHost('exchange', request)` and `JavaScriptSandbox.exchange`|Register `tool({ name, sync: true, actions })` and call `sandbox.name.action(input)` without `await`. Zig sets `Custom.sync`, and Rust calls `sync_action`.|
|`sandbox` on `js.spawn`, `js.session.create` and `js.restore`, and Zig and Rust `Grants`|Restore or spawn through a `scope` with the narrower permissions. Zig `restoreScoped` and Rust `restore_scoped` are gone. Rust `restore_with_limits` keeps the limits argument.|
|`javascript({ image: module })` with a custom-built Wasm module|Pass the module as `javascript({ module })`. `image` now takes the bytes of [`Image.build`](#images).|
|Zig `Cell.Tree.create(memory, fuel)` and `Cell.openIsolated(memory, fuel)`|Pass a runtime image as the third argument, or `&.{}` for the linked one. `Limits.image` selects it for `Cell.open` and `Cell.thaw`.|
|Rust exhaustive matches on `sandbox::HostError`|Handle `InvalidImage` and `ImageSetup(text)`.|
|A raw Wasm host that passes only WASI imports|Add `zembed.journal(cell, kind)`. It returns wall time for kind 0, monotonic time for 1 and a number in [0, 1) for 2. Only cells after `zcc_journal(cell, 1)` call it.|

In a [manual cell](#manual), the guest expression `tools.price()` still creates a pending call named `price` for the host to settle. Automatic runs route only qualified names such as `market.price`.

Fresh runs accept erasable TypeScript by default. Register `javascript({ typescript: false })` for JavaScript alone. Manual cells and session turns still need `language: 'ts'` for typed source.

> **Check file access**
>
> The default sandbox reads and writes the [virtual filesystem](#files) under `/work`. A view with only `js` excludes `fs`, and no view reaches host files.
