# Rust

Use a Rust toolchain with edition 2024 support and Zig 0.17.1 on `PATH`. The crate builds the native engine through Zig.

Start with `Os::new()?` or register a [tool](#tools) with `Os::with_tool(name, handler)?`. For several tools, chain `.tool(name, handler)` on `os::JavaScriptOptions::default()` and pass the result to `Os::with_program`.

`Os::create` accepts `os::Create` for machine limits, file seeds and program registrations. `Os::create_lite` takes the same options without defaults. `Os::with_program` keeps the other default program.

Pass source directly to `exec` and `spawn` on the JavaScript program or a session. For a custom ceiling, pass `os::Exec::from(source).fuel(100_000)` to `os.js.exec`. Use `os.js.new_session()?` for default session options.

Await `os.js.exec` on the application executor and check `os::Outcome::Exited(0)` before using the output. Call `os.close()` to stop the machine.

Add the crate with `cargo add --git https://github.com/wevm/zembed zembed`. The native tabs use `use zembed::{Os, os}` in an async function. For examples that combine error types, return `Result<(), Box<dyn std::error::Error>>` and finish with `Ok(())`.

`os.js.spawn_reusing(options, Some(previous))` consumes the previous cell and reuses its allocation when limits match. The next module starts with fresh globals. On a cell or turn, `drain_events()` moves the latest events out of the report.

Use `Call::id` to identify a pending request. On a cell or turn, `settle_json(id, raw, failed)` accepts a validated `RawValue`. Set `failed` to reject instead of resolve. This avoids a second JSON conversion.

On `wasm32-unknown-unknown`, call `WasmHost::install` before opening cells. Supply `wall_ms`, `monotonic_ms` and `seed` functions. The first installation lasts for the instance.

**Example: run a native tool.**

```sh
# Run the OS example from the zembed checkout.
cargo run --example os
```

The [Rust host](https://github.com/wevm/zembed/blob/c36c110/bindings/rust/examples/os.rs) registers `price` with `Os::with_tool`. The handler returns a future for `json!(21)`. The program prints `[Text("42")]`.

The [session example](https://github.com/wevm/zembed/blob/c36c110/bindings/rust/examples/session.rs) runs several turns in one realm. The [cell example](https://github.com/wevm/zembed/blob/c36c110/bindings/rust/examples/cell.rs) resumes a pending call manually.

> **Tool lifetime**
>
> The closure takes a `u32` call ID and a JSON value. Both the `FnMut` closure and its future require `Send + 'static`. Move owned inputs into `async move`. The SDK boxes the future. A tool that waits on I/O needs an executor that wakes it.
