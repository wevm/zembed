# SDK reference

This page maps each sandbox operation to its name in the TypeScript, Zig and Rust SDKs. A harness ported between hosts keeps the same concepts and calls.

TypeScript imports `Sandbox`, `Image` and `Errors` from `zembed`, tool registrations from `zembed/tools` and stores from `zembed/stores`. Zig imports the `sdk` module. Rust imports `Sandbox` and the `sandbox` and `image` modules from the `zembed` crate. Each page linked in the first column explains the operation and its options.

|Operation|TypeScript|Zig|Rust|
|---|---|---|---|
|[Register a tool](#install-tools)|`javascript`, `fs`, `tool`|`sdk.javascript`, `sdk.fs`, `sdk.tool`|`sandbox::javascript`, `sandbox::fs`, `sandbox::tool`|
|[Keep files in host storage](#backends)|`fs({ backend, root })`|`sdk.fs(.{ .backend = ..., .root = ... })`|`sandbox::FsOptions { backend, root }`|
|[Build an image](#images)|`Image.build`, `Image.validate`|`sdk.images.build`, `sdk.images.validate`|`image::build`, `image::validate`|
|[Create](#sandbox)|`Sandbox.create`|`sdk.Sandbox.create`|`Sandbox::new`, `Sandbox::with_tool`, `Sandbox::create`|
|[Create with listed tools only](#install-tools)|`Sandbox.create` from `zembed/lite`|`sdk.Sandbox.createLite`|`Sandbox::create_lite`|
|[Open a store](#persistence)|`memory()`, `sqlite(db, { key })`|`sdk.stores.memory`, `sdk.stores.sqlite`|`sandbox::Store::memory`, `sandbox::Store::sqlite`|
|[Claim stored files](#persistence)|`Sandbox.restore`, also from `zembed/lite`|`sdk.Sandbox.restore`, `restoreLite`|`Sandbox::restore`, `Sandbox::restore_lite`|
|[Type an action's input](#custom-tools)|`action({ input, run })` with a Standard Schema|`sdk.action(Input, run)`|A `Deserialize` input in `action` or `sync_action`|
|[Reject a call with a message](#custom-tools)|`throw new Errors.ActionError(message)`|`.{ .message = ... }`|`Err(ActionError)`|
|[Call an action](#custom-tools)|`sandbox.market.price(input)`|`sandbox.invoke(.{ .name, .input })`|`sandbox.invoke(name, input)`|
|[Use files](#files)|`sandbox.fs.readText`, `writeFile` and the rest|`sandbox.fs.readText`, `writeFile` and the rest|`sandbox.fs.read_text`, `write_file` and the rest|
|[Edit a file](#edits)|`fs.edit(file, { oldText, newText })`|`fs.edit(.{ .file, .old_text, .new_text })`|`fs.edit(file, old, new, all)`|
|[Retry an edit](#edits)|`fs.edit` with `request`|`fs.edit` with `.request`|`fs.edit_with_request`|
|[Inspect grants](#permissions)|`capabilities`|`capabilities`|`capabilities()`|
|[Restrict](#scopes)|`scope(options)`|`scope(.{ ... })`|`scope(sandbox::Scope)`|
|[Revoke a view](#scopes)|`view.revoke()`|`view.revoke()`|`view.revoke()`|
|[Run a script](#javascript)|`js.exec(source, options)`|`js.exec(source, .{ ... })`|`js.exec(source)`, `js.exec_with(source, sandbox::Exec)`|
|[Pass inputs to a run](#inputs)|`js.exec` with `context`, `bytes` and `onEvent`|`js.exec` with `.context`, `.bytes`, `.on_event` and `.event_context`|`sandbox::Exec` with `context`, `bytes` and `on_event`|
|[Start a manual cell](#manual)|`js.spawn(source, options)`|`js.spawn(source, .{ ... })`|`js.spawn(source)`, `js.spawn_with(source, options)`|
|[Resume a cell](#snapshots)|`js.restore(options)`|`js.restore(bytes)`|`js.restore(bytes)`, `restore_with_limits`|
|[Open a session](#sessions)|`js.session.create`, `js.session.restore`|`js.session.create`, `js.session.restore`|`js.session().create`, `js.session().restore`, `js.new_session()`|
|[Observe turns](#session-events)|`session.on(name, fn)`|`session.on(kind, context, fn)`|`session.on(kind, f)`|
|[Detach a listener](#session-events)|`unsubscribe()`, `session.off(name, fn)`|`session.off(id)`|Drop the `Subscription`|
|[Active turn](#recovery)|`session.current`|`session.current()`|`session.current()`|
|[Inspect a stop](#manual)|`cell.state`|`cell.state()`|`cell.state()`|
|[Settle a call](#manual)|`resolve`, `reject`, `proceed`|`resolve`, `reject`, `proceed`|`resolve`, `reject`, `proceed`|
|[Save](#snapshots)|`snapshot()`|`snapshot(writer)`|`snapshot()`|
|[Shut down](#cancellation)|`await sandbox.close()`|`sandbox.close()`|`sandbox.close()`|
|Release memory|`close()` on a cell or session, `await using` on a sandbox|`deinit()`|Drop the value|

A session supports `exec`, `spawn` and `snapshot`. A manual cell or turn supports `proceed`, `resolve`, `reject` and `snapshot`. Zig returns `void` from each step, so read `state()` again after it.

**Results.** TypeScript's `js.exec` resolves to a result with `status` `ok`, `failed`, `denied`, `limited` or `cancelled`. Zig returns a `Run` or `error.Failed`, `error.Denied`, `error.Limited` or `error.Canceled`, with details in an optional `Diagnostics`. Rust returns `Result<Run, RunError>`. [Errors](#errors) lists each case.

**Host failures.** TypeScript throws `Sandbox.HostError` from sandbox operations and `Errors.HostError` from cells, each with a stable `code`. Zig returns named errors. Rust returns `sandbox::HostError`, or `RunError::Host` during a run, and `zembed::Error` from cells.

> **Declarations**
>
> The TSDoc in `bindings/ts/src`, the doc comments in `src/sdk/root.zig` and the Rust crate docs describe every option. This table names the entry points only.
