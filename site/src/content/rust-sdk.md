# Rust SDK

The Rust SDK runs Zembed natively and on `wasm32-unknown-unknown`, with edition 2024.

Features choose what the build links. Creation returns `HostError::Unsupported` for a library in `JavaScriptOptions::lib` that the build lacks.

|Feature|Adds|
|---|---|
|`web`|The Web library, such as `TextEncoder`|
|`node`|The Node library, which includes `web`|
|`intl`|`Intl` and `Temporal`|
|`sqlite`|`runtime::Store::sqlite` for [persistence](#persistence)|

**Prebuilt cores.** The build script downloads the release's core for Linux, macOS 11 or Windows on x86-64 or ARM64. It checks the SHA-256 pinned in `cores.sha256`, and a mismatch fails the build.

**Offline builds.** `ZEMBED_LIB_DIR` names a directory that holds the library, and the checksum check still applies.

```sh
# Fetch the crate and its core, then build without the network.
cargo fetch --locked
curl -fLO --create-dirs --output-dir vendor/zembed \
  https://github.com/wevm/zembed/releases/download/v0.34.1/zembedcore-v0.34.1-x86_64-unknown-linux-gnu-node.a
ZEMBED_LIB_DIR=vendor/zembed cargo build --locked --offline --release
```

**Builds from source.** The `sqlite` feature and `wasm32-unknown-unknown` build the core from a checkout with the tools of `tools/ci/install.sh` and `tools/toolchain.sh`. `ZEMBED_BUILD=source` forces it.

**Runs and actions.** Every run is a future that returns `Ok(Run)` or a `RunError` holding the output before the stop. An action returns a future of a JSON `Value`, and cancellation drops it.

**Bare WebAssembly.** On `wasm32-unknown-unknown`, call `WasmHost::install` before opening cells. The host drives timers itself.

**Example: quote a price with shipping.** One tool holds both actions, and the script calls them in parallel.

```rust
// Register two actions on one tool, then await the run.
use zembed::{Output, Runtime, json, runtime};

async fn quote() -> Result<(), Box<dyn std::error::Error>> {
    let runtime = Runtime::with_tool(
        // [!code highlight:4]
        runtime::tool("market")
            .action("price", |_, _: zembed::Value| async {
                Ok(json!(40))
            })
            .action("shipping", |_, _: zembed::Value| async {
                Ok(json!(2))
            }),
    )?;

    let run = runtime
        .js
        .exec(
            "
        const [price, shipping] = await Promise.all([
          tools.market.price(),
          tools.market.shipping(),
        ])
        text(price + shipping)
    ",
        )
        .await?;

    assert_eq!(run.output, [Output::Text("42".into())]);
    runtime.close();
    Ok(())
}
```

The script prints `42`. `runtime.close()` stops any remaining runs.

```sh
# Run the runtime example from the zembed checkout.
cargo run --example runtime
```

> **More programs**
>
> The [session example](https://github.com/wevm/zembed/blob/main/bindings/rust/examples/session.rs) runs several turns in one realm. The [cell example](https://github.com/wevm/zembed/blob/main/bindings/rust/examples/cell.rs) settles a call by hand.
