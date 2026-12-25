# Status and error codes

Each run ends in one status, and each request that cannot start throws one code.

|Status|Meaning|
|---|---|
|`ok`|The guest finished.|
|`failed`|The guest threw or had a syntax error. Read `error.message` and, when present, `error.stack`.|
|`denied`|The guest called a tool outside its grants. `tool` names the call, such as `fs.readText`.|
|`limited`|The run reached a ceiling. `limit` names `fuel`, `memoryBytes`, `operations` or `outputBytes`.|
|`cancelled`|The host cancelled the run, revoked its view or closed the owner.|

**Status per SDK.** TypeScript returns the status as a field. Rust returns `Ok(Run)` or a `RunError` variant: `Failed`, `Denied`, `Limited`, `Cancelled` or `Host`. Zig returns a `Run` or `error.Failed`, `error.Denied`, `error.Limited` or `error.Canceled`, with the details in an optional `Diagnostics`. Swift returns a `Run` or throws a `RunError` case: `.failed`, `.denied`, `.limited`, `.cancelled` or `.host`.

**Stored values.** A session turn that stops early still reports the values it stored, since the next turn reads them. TypeScript returns them in `stored`, Rust in `RunError::stored()`, Swift in the `stored` of `.failed`, `.denied` and `.limited`, and Zig in `Diagnostics.stored`.

**Host errors.** A request that cannot start throws instead of returning a result. TypeScript throws `Runtime.HostError`, Rust returns `HostError`, Swift throws `HostError`, such as `HostError.closed`, and Zig returns an admission error.

|Host error code|What to check|
|---|---|
|`closed`|The owner closed or the view was revoked.|
|`denied`|A scope asked for a tool, path, variable or host its parent lacks.|
|`limit`|A ceiling is out of range, or all 256 action slots are busy.|
|`unsupported`|An option is malformed or names a key the core cannot apply, or the build lacks a requested library.|
|`invalid-image`|The image came from another engine build or library, or its bytes are damaged.|
|`invalid-locale`|A locale file is damaged, names another tag or repeats one.|

**Cell errors.** Manual cells and sessions throw `Errors.HostError` for misuse of their own protocol. A runtime call throws it too when the code belongs to the cell, such as `restore` or `stale-snapshot`. [`Image.build`](#images) throws it for a failed setup script.

**One table names every error.** The contract's `errors` table maps each core status to a runtime call's name and a cell call's name. TypeScript's two classes, Rust's `HostError` and `Error`, and Swift's `HostError` take their names from it.

|Cell error code|What to check|
|---|---|
|`closed`|The application used a cell after closing it.|
|`busy`|A session turn is still active.|
|`session-unavailable`|The session failed to start. Restore the last usable checkpoint.|
|`not-paused`|`proceed` only follows a pause.|
|`unknown-call`|The ID is not pending. A settled or cleared call takes no answer.|
|`restore`|The snapshot or image bytes are damaged, or the heap ceiling or phase does not match.|
|`stale-snapshot`|The workspace, grants or image changed since the checkpoint, or another build wrote a session snapshot.|
|`incompatible`|Another release wrote the checkpoint. `reason` names its `format`, `spec-version` or `fingerprint`. See [recovery](#recovery).|
|`diverged`|A replay met a call or a clock read that its answers do not match, or the run ended first.|
|`image-setup`|A setup script failed. The message starts with the setup error's name.|
|`invalid-json`|A value at the host boundary is not JSON, or a cell option names a key the cell cannot apply.|
|`limit`|A numeric limit is out of range, or live data exceeds the heap.|
|`unsupported`|The cell cannot capture its state, or the core refused the call for a reason without its own code.|
|`report-limit`|A manual cell emitted too much between two stops. An automatic run returns `limited` with `outputBytes` instead.|
|`timer-limit`|A timer delay or the number of timers is out of range.|
|`invalid-report`|The bridge and wasm module versions differ.|

**Guest messages.** A failed file call reads its Node code, such as `ENOENT` or `EXDEV`, which the error also carries as `code`. Malformed file input reads `Tool failed`, and a refusal reads `Denied` in Zig and Rust. A nested script or a file read past its view's memory reads `Limit`.

> **Waits without a pending call**
>
> A run that reports `The cell waits without a pending call.` holds a promise that no tool, timer or queued job can settle. A cell with manual timers or a restored cell keeps waiting instead.
