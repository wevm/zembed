# Embedding with Rust

Use a Rust toolchain that supports edition 2024, with Zig 0.17.1 on `PATH`. The crate builds the native engine through Zig. Add the dependency from the repository in the consuming project.

```sh
# Add the SDK to a Cargo project.
cargo add --git https://github.com/wevm/zembed zembed
```

`Runtime::new()` creates a default runtime. Use `Runtime::with_options` for shared handlers and limits. `run` returns a future. The manual API exposes `start`, `state`, `snapshot`, `restore`, `resolve`, `reject` and `proceed`.

The [Rust example](https://github.com/wevm/zembed/tree/db4d4e0e178db77e0958185eec975274787f7b3d/bindings/rust/examples/cell.rs) starts a TypeScript guest, snapshots its pending call and drops the first cell. The restored cell receives 10,000 and sums the integers across several slices.

```sh
# Run from the zembed checkout.
cargo run --example cell
```

On `wasm32-unknown-unknown`, install `WasmHost` with wall and monotonic clocks and a seed source before starting a cell. Drive pending timers manually. The automatic driver returns `Error::Timer` on that target.

> **Expected output**
>
> `[Output(Text("50005000"))]`. The `web` and `node` Cargo features select larger libraries. [Runtime options](https://github.com/wevm/zembed/tree/db4d4e0e178db77e0958185eec975274787f7b3d/bindings/rust/examples/defaults.rs)
