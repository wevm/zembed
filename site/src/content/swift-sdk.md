# Swift SDK

The Swift SDK runs the sandbox natively on macOS 14 and iOS 17, with Swift 6 and Xcode 16.

Each release ships `Zembed.xcframework` with the default `esnext` library. Depend on the `Zembed` product.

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

**Other libraries need a local build.** Run `zig build swift` with Zig 0.17.1 and an option below, then add `bindings/swift` as a local package.

|Option|Links|
|---|---|
|None|The default `esnext` library|
|`-Dlib=web`|The Web library, such as `TextEncoder`|
|`-Dlib=node`|The Node library, which includes `web`|
|`-Dintl=true`|`Intl` and `Temporal`|

**Runs and actions.** A run returns a `Run` or throws a `RunError` with the output before the stop. An action takes `Json` or a `Decodable` input and throws `ToolError` to reject the call.

**Example: quote a price with shipping.** One tool holds both actions, and the script calls them in parallel.

```swift
// Register two actions on one tool, then await the run.
import Zembed

let sandbox = try await Sandbox.with(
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
