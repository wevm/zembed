# SDK reference

The tabs name the host language. JavaScript examples use the TypeScript SDK. Native examples reuse the imports and owner from [Getting started](#install) unless they create a different machine.

|Operation|JavaScript|Zig|Rust|
|---|---|---|---|
|[Register](#cells)|`javascript`|`sdk.javascript`|`Os::with_tool`, `os::JavaScriptOptions::tool`, `os::javascript`|
|[Create](#os)|`Os.create`|`sdk.Os.create`|`Os::new`, `Os::with_program`, `Os::create`|
|[Create with explicit programs only](#os)|`Os.create` from `zembed/lite`|`sdk.Os.createLite`|`Os::create_lite`|
|[Inspect](#os)|`capabilities`|`capabilities`|`capabilities()`|
|[Restrict](#permissions)|`scope`|`scope`|`scope`|
|[Register files](#files)|`fs()`|`sdk.fs()`|`os::fs()`|
|Read bytes|`fs.readFile`|`fs.readFile`|`fs.read_file`|
|Create or replace bytes|`fs.writeFile`|`fs.writeFile`|`fs.write_file`|
|Append bytes|`fs.appendFile`|`fs.appendFile`|`fs.append_file`|
|Read lines|`fs.readText`|`fs.readText`|`fs.read_text`|
|Create or replace text|`fs.writeText`|`fs.writeText`|`fs.write_text`|
|Edit observed text|`fs.edit`|`fs.edit`|`fs.edit`|
|[Run](#errors)|`js.exec`|`js.exec`|`js.exec`|
|[Start a cell](#states)|`js.spawn`|`js.spawn`|`js.spawn`|
|[Resume](#restore)|`js.restore`|`js.restore`|`js.restore`|
|[Session factory](#sessions)|`js.session`|`js.session`|`js.session()`|
|[Observe turns](#events)|`session.on(name, fn)`|`session.on(kind, context, fn)`|`session.on(kind, f)`|
|[Detach](#events)|`unsubscribe()` or `session.off(name, fn)`|`session.off(id)`|`drop(subscription)`|
|[Active turn](#recovery)|`current`|`current()`|`current()`|
|[Inspect stop](#states)|`state`|`state()`|`state()`|
|[Save](#snapshots)|`snapshot()`|`snapshot(writer)`|`snapshot()`|
|[Shutdown](#cancellation)|`await os.close()`|`os.close()`|`os.close()`|
|Release|`close()`|`deinit()`|`drop`|

Every session factory supports `create` and `restore`. A session supports `exec`, `spawn` and `snapshot`. A cell or manual turn supports `proceed`, `resolve`, `reject` and `snapshot`. Zig returns `void` on success. Read `state()` again after each step.

**JavaScript and TypeScript.** Import `Os` and `Errors` from `zembed` and `fs` and `javascript` from `zembed/programs`. `addEventListener` and `removeEventListener` alias `on` and `off`. Other methods with arguments take one options object. The owner includes every view method.

|Owner or view|Contract|
|---|---|
|`Os.create`|Install JavaScript and private files. `programs` replaces matching defaults. Returns a promise for the owner.|
|`capabilities`|Read `languages` and `hostTools`.|
|`scope`|Restrict `programs`, `tools`, file `permissions` or `limits`. Set `cwd` for relative paths. Returns a view.|
|`js.exec`|Pass `source` and optionally `programs`, `tools`, `limits` and `signal`. Await an `Os.Result`.|
|`close()`|Owner only. Await shutdown or use `await using`.|

On the owner, `javascript` accepts `tools`, `lib`, `typescript`, `module` or `image`, `sandbox` and cell `limits`. The [program declaration](https://github.com/wevm/zembed/blob/c36c110/bindings/ts/src/programs/index.ts) defines these defaults.

|Owner operation|Contract|
|---|---|
|`js.spawn`|Pass `source` and optionally `language`, `limits`, `allTools`, `stored`, `storageBytes` and `sandbox`. Returns a cell.|
|`js.session.create`|Same options except `source` and `language`. Returns an idle session.|
|`js.restore`|Pass cell `snapshot` bytes and optional `limits` and `sandbox`.|
|`js.session.restore`|Same inputs for a session checkpoint. Check `current` before the next turn.|

`session.spawn` takes `source`, optional `language` and turn limits (`maxChecks`, `slice`). `session.exec` adds `signal`, `onEvent` and a subset of the original handlers by name. It returns a promise for `Result`. The session fixes its heap at creation.

|Live cell|Contract|
|---|---|
|`state`|Latest status, events, pending calls and any failure.|
|`proceed()`|Continue a pause. Returns the next state.|
|`resolve`|Supply `id` and JSON `value`. Returns the next state.|
|`reject`|Supply tool `id` and `message`. Returns the next state.|
|`snapshot()`|Copy a suspended computation into a `Uint8Array`. Sessions also support idle checkpoints.|
|`close()`|Release a cell or session synchronously. Safe to repeat.|

**Zig.** [The SDK module](https://github.com/wevm/zembed/blob/c36c110/src/sdk/root.zig) takes `Os.Create`, `Os.Scope` and `Os.Exec` for machine operations. Check `Os.Receipt.status` for the outcome. Admission errors return through the error union.

Use `Options` for a cell, `SessionOptions` for a realm and `TurnOptions` for one module. A turn can restrict the session’s `Host` callbacks. It cannot replace them. `Result` owns the turn’s output and writes.

**Rust.** [The crate](https://github.com/wevm/zembed/tree/c36c110/bindings/rust/src) separates `os::HostError` at admission from `os::Outcome` on a receipt. Cells and sessions return `zembed::Error`. A tool returns JSON or a `ToolError`. Convert a guest-facing message with `Err(message.into())`.

Pass `&str` to `exec` or `spawn` for JavaScript with inherited limits. For fresh runs, customize `os::Exec::from(source)` or `SpawnOptions::from(source)`. Start a session with `js.new_session()` or pass `SessionOptions` to `js.session().create`.

For manual turns, `TurnOptions` selects source, language and `TurnLimits`. For automatic turns, `ExecOptions::from(source).on_event(handler)` observes each effect. Read output, stored writes and guest errors from `ExecResult`.

> **Declarations**
>
> Compare [Os.Result](https://github.com/wevm/zembed/blob/c36c110/bindings/ts/src/Os.ts) with the session [Result and cell State](https://github.com/wevm/zembed/blob/c36c110/bindings/ts/src/Cell.ts). Each has a different status set.
