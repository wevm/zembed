# Cell library sources

The Web and Node scripts come from [Nanocode's image](https://github.com/nanocodexyz/nanocode/tree/ab5100fb15f9ebc1759c8b46b7b80ff341cf4669/crates/runtime/code-mode-engine/src/image).
Nanocode offers them under [MIT](LICENSE-MIT) or [Apache 2.0](LICENSE-APACHE).
The [Noble bundle](noble/README.md) retains the MIT licenses for
[hashes](noble/LICENSE-hashes) and [ciphers](noble/LICENSE-ciphers).
The [URL mapping tables](idna/README.md) use Unicode 18.0.0.

The Web and Node images include [Nanocode's WebAssembly runtime](https://github.com/nanocodexyz/nanocode/blob/788ed98bdb0315a24b0be7e09b5d0de479676aa1/crates/patches/djs/builtins/wasm/runtime.js)
under the [MIT license](wasm/LICENSE-MIT). It compiles guest modules to JavaScript inside the cell.
It omits SIMD, threads, exceptions, memory64 and GC.

`library_scripts` in `src/apps/jsimage/library.blood` follows the order in Nanocode's `crates/runtime/code-mode-engine/build.rs`.
It omits Nanocode's value helpers, tool setup, journal and startup hooks.
Each library shares one private scope. Custom scripts run after it.

Zembed supplies its own host bridge, random bytes and workspace information.
The Web library sends simple HTTPS GET requests through the `net.fetch` action.
The host checks each hop, including redirects, and sends it through a registered transport.
The image opens no sockets.

The Node library keeps `/tmp` private even with a workspace provider.
Renames and hard links across this boundary fail with `EXDEV`.
Without a provider, the cell owns the entire file system.

Run `node --no-warnings tests/lib/run.mjs node` for both hosts. Substitute `web` or `esnext` to check the smaller images.
The [conformance corpus](../../tests/lib/) lists upstream sources and coverage limits.
