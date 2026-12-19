# Rust SDK

The Rust SDK runs the sandbox natively and on `wasm32-unknown-unknown`. It needs a toolchain with edition 2024.

**Manual cells.** `State.pending` uses `Pending` in place of `Vec<Call>`. Iterate over `&state.pending` to borrow calls in issue order. In a `State` literal, convert a vector with `pending: calls.into()`. To own a vector, use `state.pending.into_iter().collect::<Vec<_>>()`.

Add a tagged release with `cargo add --git https://github.com/wevm/zembed --tag v0.34.1 zembed`, with the tag of the latest release. Features choose what the build links.

|Feature|Adds|
|---|---|
|`web`|The Web library, such as `TextEncoder`|
|`node`|The Node library, which includes `web`|
|`intl`|`Intl` and `Temporal`|
|`sqlite`|`sandbox::Store::sqlite` for [persistence](#persistence)|

List the libraries a sandbox needs in `JavaScriptOptions::lib`. Creation returns `HostError::Unsupported` for one the build does not link.

**Prebuilt cores.** Each release publishes the sandbox core as a static library for six targets and six images, and the crate pins each file's SHA-256 in `cores.sha256`. The build script downloads the library for the Cargo target with `curl` and checks its checksum and object format. A mismatch fails the build.

|Target|Library|
|---|---|
|`x86_64-unknown-linux-gnu`, `aarch64-unknown-linux-gnu`|`libzembedcore.a`|
|`x86_64-apple-darwin`, `aarch64-apple-darwin`|`libzembedcore.a`, macOS 11 or later|
|`x86_64-pc-windows-msvc`, `aarch64-pc-windows-msvc`|`zembedcore.lib`|

The `web`, `node` and `intl` features select the image, as in `zembedcore-v0.34.1-aarch64-apple-darwin-node-intl.a`. `SHA256SUMS` on the release lists every file.

**Offline builds.** Set `ZEMBED_LIB_DIR` to a directory that holds the release's library, and the build reads it there instead of downloading. The checksum check still applies. A build that runs `cargo fetch` first and then `cargo build --offline` downloads the library beside the fetch.

```sh
# Fetch the crate and its core, then build without the network.
cargo fetch --locked
curl -fLO --create-dirs --output-dir vendor/zembed \
  https://github.com/wevm/zembed/releases/download/v0.34.1/zembedcore-v0.34.1-x86_64-unknown-linux-gnu-node.a
ZEMBED_LIB_DIR=vendor/zembed cargo build --locked --offline --release
```

**Builds from source.** The `sqlite` feature, `wasm32-unknown-unknown`, `ZEMBED_IMAGE_SCRIPTS` and `ZEMBED_IMAGE_CONTRACT` build the core from a checkout with Zig 0.17.1. A checkout without a pinned library also builds from source, and `ZEMBED_BUILD=source` forces it. A build for the host compiles `ReleaseSafe`, and `ZEMBED_CORE_OPTIMIZE=Debug` builds in seconds and runs slower. A packaged crate outside a checkout reports the missing library instead.

**Custom images on a prebuilt core.** `image::build` runs setup scripts on the linked realm at run time, so a prebuilt `node` and `intl` core needs no Zig. A snapshot taken on one [image](#images) refuses to restore on another, so a changed script retires old snapshots as a new contract ID does.

**Runs and actions.** Every run is a future, so await it on the application's executor. It returns `Ok(Run)` or a `RunError` that keeps the output before the stop.

An action is a closure that returns a future of a JSON `Value`, and cancellation drops the future. An action that waits on I/O needs an executor that wakes it.

**Fewer copies.** `spawn_reusing(source, options, Some(previous))` reuses a finished cell's allocation when its limits match. On a cell or turn, `drain_events()` moves the latest events out of the report. `settle_json(id, raw, failed)` answers a call with a validated `RawValue`, without a second JSON conversion.

**Bare WebAssembly.** On `wasm32-unknown-unknown`, call `WasmHost::install` before opening cells. It supplies `wall_ms`, `monotonic_ms` and `seed`, and lasts for the instance. The host drives timers itself, since it has no timer thread.

**Example: quote a price with shipping.** One tool holds both actions, and the script calls them in parallel.

```rust
// Register two actions on one tool, then await the run.
use zembed::{Output, Sandbox, json, sandbox};

async fn quote() -> Result<(), Box<dyn std::error::Error>> {
    let sandbox = Sandbox::with_tool(
        // [!code highlight:4]
        sandbox::tool("market")
            .action("price", |_, _: zembed::Value| async {
                Ok(json!(40))
            })
            .action("shipping", |_, _: zembed::Value| async {
                Ok(json!(2))
            }),
    )?;

    let run = sandbox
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
    sandbox.close();
    Ok(())
}
```

The script prints `42`. `sandbox.close()` stops any remaining runs.

```sh
# Run the sandbox example from the zembed checkout.
cargo run --example sandbox
```

> **More programs**
>
> The [session example](https://github.com/wevm/zembed/blob/main/bindings/rust/examples/session.rs) runs several turns in one realm. The [cell example](https://github.com/wevm/zembed/blob/main/bindings/rust/examples/cell.rs) settles a call by hand.
