# Embedding with Rust

Use a Rust toolchain with edition 2024 support and Zig 0.17.1 on `PATH`. The crate builds the native engine through Zig.

Pass the program to `Os::create`. Await `os.js.exec` on the application executor and check `os::Outcome::Exited(0)` before using the output. Call `os.close()` to stop the machine.

**Example: run a native tool.**

```sh
# Run the OS example from the zembed checkout.
cargo run --example os
```

The [Rust host](https://github.com/wevm/zembed/blob/f602298/bindings/rust/examples/os.rs) registers `price` with `os::javascript`. The handler returns a future for `json!(21)`. The program prints `[Text("42")]`.

The [session example](https://github.com/wevm/zembed/blob/f602298/bindings/rust/examples/session.rs) runs several turns in one realm. The [cell example](https://github.com/wevm/zembed/blob/f602298/bindings/rust/examples/cell.rs) resumes a pending call manually.

> **Tool lifetime**
>
> A tool that waits on I/O needs an executor that wakes the pending future.
