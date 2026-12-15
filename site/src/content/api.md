# SDK reference

The tabs name the host language. JavaScript examples use the TypeScript SDK. Native examples reuse the imports and owner from [Getting started](#install) unless they create a different sandbox.

|Operation|JavaScript|Zig|Rust|
|---|---|---|---|
|[Register](#tools)|`javascript`, `tool`|`sdk.javascript`, `sdk.tool`|`sandbox::javascript`, `sandbox::tool`|
|[Create](#sandbox)|`Sandbox.create`|`sdk.Sandbox.create`|`Sandbox::new`, `Sandbox::with_tool`, `Sandbox::create`|
|[Create with explicit tools only](#sandbox)|`Sandbox.create` from `zembed/lite`|`sdk.Sandbox.createLite`|`Sandbox::create_lite`|
|[Keep private files](#stores)|`memory()` or `sqlite(db, { key })`|`sdk.stores.memory` or `sdk.stores.sqlite`|`sandbox::Store::memory` or `sandbox::Store::sqlite`|
|[Claim private files](#stores)|`Sandbox.restore`|`sdk.Sandbox.restore`|`Sandbox::restore`|
|[Retry an edit](#stores)|`fs.edit` with `request`|`fs.edit` with `.request`|`fs.edit_with_request`|
|[Inspect](#sandbox)|`capabilities`|`capabilities`|`capabilities()`|
|[Restrict](#permissions)|`scope`|`scope`|`scope`|
|[Revoke a view](#permissions)|`view.revoke()`|`view.revoke()`|`view.revoke()`|
|[Run](#errors)|`js.exec`|`js.exec`|`js.exec`|
|[Start a cell](#states)|`js.spawn`|`js.spawn`|`js.spawn`|
|[Resume](#restore)|`js.restore`|`js.restore`|`js.restore`|
|[Session factory](#sessions)|`js.session`|`js.session`|`js.session()`|
|[Observe turns](#events)|`session.on(name, fn)`|`session.on(kind, context, fn)`|`session.on(kind, f)`|
|[Detach](#events)|`unsubscribe()` or `session.off(name, fn)`|`session.off(id)`|`drop(subscription)`|
|[Active turn](#recovery)|`current`|`current()`|`current()`|
|[Inspect stop](#states)|`state`|`state()`|`state()`|
|[Save](#snapshots)|`snapshot()`|`snapshot(writer)`|`snapshot()`|
|[Shutdown](#cancellation)|`await sandbox.close()`|`sandbox.close()`|`sandbox.close()`|
|Release|`close()`|`deinit()`|`drop`|

Every session factory supports `create` and `restore`. A session supports `exec`, `spawn` and `snapshot`. A cell or manual turn supports `proceed`, `resolve`, `reject` and `snapshot`. Zig returns `void` on success. Read `state()` again after each step.

**JavaScript and TypeScript.** Import `Sandbox` and `Errors` from `zembed` and `javascript` and `tool` from `zembed/tools`. `addEventListener` and `removeEventListener` alias `on` and `off`. Use `exec(source, options?)` and `spawn(source, options?)` on JavaScript and sessions. Only a view exposes `revoke`.

|Owner or view|Contract|
|---|---|
|`Sandbox.create`|Install JavaScript and private files. `tools` adds custom tools or replaces matching defaults. Returns a promise for the owner.|
|`capabilities`|Read `cwd`, `permissions`, `limits`, `languages` and custom `tools`.|
|`scope`|Set `cwd` and narrow `permissions`, `tools` or `limits`. Returns a view.|
|`revoke()`|Expire a view and all its descendants without closing the owner.|
|`js.exec`|Pass `source` and optional `tools`, `limits`, `signal`, `context`, `bytes` and `onEvent`. Await a `Sandbox.Result`. See [cell inputs](#inputs).|
|`close()`|Owner only. Await shutdown or use `await using`.|

On the owner, `javascript` accepts `lib`, `typescript`, `module` or `image`, `sandbox` and cell `limits`. Configure [host file and network access](#workspace) with `javascript({ sandbox: ... })`.

|Owner operation|Contract|
|---|---|
|`js.spawn`|Pass `source` and optionally `context`, `bytes`, `language`, `limits`, `allTools`, `stored`, `storageBytes` and `sandbox`. Returns a cell. See [cell inputs](#inputs).|
|`js.session.create`|Same options except `source` and `language`. Returns an idle session.|
|`js.restore`|Pass cell `snapshot` bytes and optional `limits` and `sandbox`.|
|`js.session.restore`|Same inputs for a session checkpoint. Check `current` before the next turn.|

`session.spawn` takes `source`, optional `language` and turn limits (`maxChecks`, `slice`). `session.exec` adds `signal` and `onEvent`. It returns a promise for `Result`. The session fixes its heap at creation.

|Live cell|Contract|
|---|---|
|`state`|Latest status, events, pending calls and any failure.|
|`proceed()`|Continue a pause. Returns the next state.|
|`resolve`|Supply `id` and JSON `value`. Returns the next state.|
|`reject`|Supply tool `id` and `message`. Returns the next state.|
|`snapshot()`|Copy a suspended computation into a `Uint8Array`. Sessions also support idle checkpoints.|
|`close()`|Release a cell or session synchronously. Safe to repeat.|

**Zig.** [The SDK module](https://github.com/wevm/zembed/blob/main/src/sdk/root.zig) takes `Sandbox.Create`, `Sandbox.Scope` and `Sandbox.Exec` for sandbox operations. Each exec returns a `Run` or an error. `error.Failed`, `error.Denied` and `error.Limited` fill the optional `Diagnostics`.

Use `Options` for a cell, `SessionOptions` for a realm and `TurnOptions` for one module. A turn can restrict the session’s `Host` callbacks. It cannot replace them. `Result` owns the turn’s output and writes.

**Rust.** [The crate](https://github.com/wevm/zembed/tree/main/bindings/rust/src) returns `Result<Run, RunError>` from every run. `RunError::Host` wraps admission failures. Manual cells return `zembed::Error`. An action returns JSON or an `ActionError`. Convert a guest-facing message with `Err(message.into())`.

Pass `&str` to `exec` or `spawn` for JavaScript with inherited limits. To pass options, use `exec_with(source, options)` or `spawn_with(source, options)`. Start a session with `js.new_session()` or pass `SessionOptions` to `js.session().create`.

For manual turns, `TurnOptions` selects language and `TurnLimits`. For automatic turns, `ExecOptions::default().on_event(handler)` observes each effect. Read output, stored writes and guest errors from `ExecResult`.

> **Declarations**
>
> Compare [Sandbox.Result](https://github.com/wevm/zembed/blob/main/bindings/ts/src/Sandbox.ts) with the session [Result and cell State](https://github.com/wevm/zembed/blob/main/bindings/ts/src/Cell.ts). Each has a different status set.
