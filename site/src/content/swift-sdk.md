# Swift SDK

The Swift SDK runs the sandbox natively on macOS 14 and iOS 17 or later. It needs Swift 6 and Xcode 16 or later.

Each release ships `Zembed.xcframework` with the default `esnext` library. Add the package by version, depend on its `Zembed` product and import `Zembed`.

```swift
// Package.swift: resolve the release's xcframework by URL and checksum.
dependencies: [
  .package(url: "https://github.com/wevm/zembed", from: "0.25.12")
],
targets: [
  .executableTarget(
    name: "App",
    dependencies: [.product(name: "Zembed", package: "zembed")])
]
```

Another library needs a local build. Run `zig build swift` in a zembed checkout with Zig 0.17.1 and the options below, then add `bindings/swift` as a local package.

|Option|Links|
|---|---|
|None|The default `esnext` library|
|`-Dlib=web`|The Web library, such as `TextEncoder`|
|`-Dlib=node`|The Node library, which includes `web`|
|`-Dintl=true`|`Intl` and `Temporal`|

The build options choose the linked library, as Cargo features do for Rust. A Swift package cannot pass features to a binary target. List the libraries a sandbox needs in `JavaScriptOptions.lib`. Creation throws `HostError.unsupported` for one the build does not link.

**Runs and actions.** Every run is `async throws`, so await it from a task. It returns a `Run` or throws a `RunError` that keeps the output before the stop.

An action is an `async` closure that takes the invocation and the input and returns a `Json` value. Throw `ToolError` to reject the guest's call with its message. Task cancellation stops a run at its next check.

`Json` carries values as `JSON.parse` and `JSON.stringify` do. A `JsonObject` keeps keys in insertion order, and `text` writes numbers as `Number.prototype.toString`, such as `1e-7` and `1e+21`. Values from the core round-trip byte for byte.

**Errors.** A request that cannot start throws `HostError`, such as `.denied`, `.closed` or `.staleSnapshot`. A run that stops early throws `RunError`: `.failed`, `.denied`, `.limited`, `.cancelled` or `.host`.

**Gaps.** The Swift SDK has memory and SQLite stores but no custom file backends yet. A scoped view runs fresh scripts but does not spawn or restore cells and sessions. Those stay on the owner.

**Example: quote a price with shipping.** One tool holds both actions, and the script calls them in parallel.

```swift
// Register two actions on one tool, then await the run.
import Zembed

let sandbox = try Sandbox.with(
  // [!code highlight:3]
  tool("market")
    .action("price") { _, _ in 40 }
    .action("shipping") { _, _ in 2 }
)

let run = try await sandbox.js.exec(
  """
  const [price, shipping] = await Promise.all([
    tools.market.price(),
    tools.market.shipping(),
  ])
  text(price + shipping)
  """)

precondition(run.output == [.text("42")])
sandbox.close()
```

The script prints `42`. `sandbox.close()` stops any remaining runs.

```sh
# Build the xcframework, then run the sandbox example from the zembed checkout.
zig build swift
swift run --package-path bindings/swift SandboxExample
```

> **More programs**
>
> The [session example](https://github.com/wevm/zembed/blob/main/bindings/swift/Examples/Session/main.swift) restores a waiting turn. The [cell example](https://github.com/wevm/zembed/blob/main/bindings/swift/Examples/Cell/main.swift) settles a call by hand.
