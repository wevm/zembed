# TypeScript SDK reference

Import `Os` and `Errors` from `zembed` and `javascript` from `zembed/programs`. Methods with arguments take one options object. The owner includes every view method.

|Owner or view|Contract|
|---|---|
|`Os.create`|Install `programs: [javascript()]` and optional `limits`. Returns a promise for the owner.|
|`capabilities`|Read `languages` and `hostTools`.|
|`scope`|Restrict `programs`, `tools` or `limits`. Returns a view.|
|`js.exec`|Pass `source`, optional scope fields and `signal`. Await an `Os.Result`.|
|`close()`|Owner only. Await shutdown or use `await using`.|

On the owner, `javascript` accepts `tools`, `lib`, `typescript`, `module` or `image`, `sandbox` and cell `limits`. The [program declaration](https://github.com/wevm/zembed/blob/f602298/bindings/ts/src/programs/index.ts) defines these defaults.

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

> **Declarations**
>
> Compare [Os.Result](https://github.com/wevm/zembed/blob/f602298/bindings/ts/src/Os.ts) with the session [Result and cell State](https://github.com/wevm/zembed/blob/f602298/bindings/ts/src/Cell.ts). Each has a different status set.
