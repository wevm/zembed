# TypeScript API at a glance

Import `Runtime` and `Errors` from `zembed`. A runtime owns one WebAssembly instance. Use separate cells for independent computations and close each manual cell explicitly.

|Operation|Result and lifetime|
|---|---|
|`Runtime.create`|Promise for a runtime. Select `lib`, `typescript`, `module` or `image`, plus policy defaults.|
|`run`|Promise for a terminal result. Adds `onEvent`, `tools` and `signal` to start options.|
|`start`|Live cell. Requires `source`. Accepts `language`, `stored`, `storageBytes`, `allTools`, `limits` and `sandbox`.|
|`restore`|Live cell from `snapshot`. Accepts `limits` and `sandbox`.|
|`cell.state`|Latest status, new events, outstanding calls and any guest error.|
|`proceed()`|Next state after a pause.|
|`resolve`|Next state after a reply with `id` and JSON `value`.|
|`reject`|Next state after a tool rejection with `id` and `message`.|
|`snapshot()`|Independent byte array for later restoration.|
|`close()`|Releases the handle. Safe to repeat.|

> **Calling convention**
>
> Methods with arguments take one options object. For example, `cell.resolve({ id, value })`. [Full declarations](https://github.com/wevm/zembed/tree/db4d4e0e178db77e0958185eec975274787f7b3d/bindings/ts/src/Runtime.ts)
