# Rust

Use a Rust toolchain with edition 2024 support and Zig 0.17.1 on `PATH`. The crate builds the native engine through Zig.

Start with `Sandbox::new()?` or add a [custom tool](#tools) with `Sandbox::with_tool`. Chain `.action(name, handler)` on `sandbox::tool("market")` to register several actions together.

Pass source directly to `exec` and `spawn` on the JavaScript tool or a session. For a custom ceiling, use `sandbox.js.exec_with(source, sandbox::Exec::default().fuel(100_000))`.

Await `sandbox.js.exec` on the application executor. It returns `Ok(Run)` or a `RunError` that keeps the output before the stop. Call `sandbox.close()` to stop the sandbox.

Add the crate with `cargo add --git https://github.com/wevm/zembed zembed`. The native tabs use `use zembed::{Sandbox, sandbox}` in an async function. For examples that combine error types, return `Result<(), Box<dyn std::error::Error>>` and finish with `Ok(())`.

`sandbox.js.spawn_reusing(source, options, Some(previous))` consumes the previous cell and reuses its allocation when limits match. The next module starts with fresh globals. On a cell or turn, `drain_events()` moves the latest events out of the report.

Use `Call::id` to identify a pending request. On a cell or turn, `settle_json(id, raw, failed)` accepts a validated `RawValue`. Set `failed` to reject instead of resolve. This avoids a second JSON conversion.

On `wasm32-unknown-unknown`, call `WasmHost::install` before opening cells. Supply `wall_ms`, `monotonic_ms` and `seed` functions. The first installation lasts for the instance.

**Example: call a native action.**

```sh
# Run the sandbox example from the zembed checkout.
cargo run --example sandbox
```

The [Rust host](https://github.com/wevm/zembed/blob/main/bindings/rust/examples/sandbox.rs) registers `market.price`. The handler returns a future for `json!(21)`. The tool prints `[Text("42")]`.

The [web example](https://github.com/wevm/zembed/blob/main/bindings/rust/examples/providers.rs) supplies a clock and a random source. The [session example](https://github.com/wevm/zembed/blob/main/bindings/rust/examples/session.rs) runs several turns in one realm. The [cell example](https://github.com/wevm/zembed/blob/main/bindings/rust/examples/cell.rs) resumes a pending call manually.

> **Action lifetime**
>
> An action that waits on I/O needs an executor that wakes the pending future.
