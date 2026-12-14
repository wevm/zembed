# Embedding with Rust

Use a Rust toolchain with edition 2024 support and Zig 0.17.1 on `PATH`. The crate builds the native engine through Zig.

```sh
# Run the OS example from the zembed checkout.
cargo run --example os
```

The [Rust host](https://github.com/wevm/zembed/blob/f602298/bindings/rust/examples/os.rs) registers `price` with `os::javascript` and passes that program to `Os::create`. The handler returns a future for `json!(21)`. Await `os.js.exec` on the application executor and check `os::Outcome::Exited(0)` before using the output.

The example prints `[Text("42")]`. Call `os.close()` to stop the machine. For several turns in one realm, follow the [session example](https://github.com/wevm/zembed/blob/f602298/bindings/rust/examples/session.rs). The [cell example](https://github.com/wevm/zembed/blob/f602298/bindings/rust/examples/cell.rs) resumes a pending call manually.

> **Tool lifetime**
>
> The example polls an immediately ready tool with a no-op waker. Use a real executor for a tool that waits on I/O.
