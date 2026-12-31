# Swift SDK

The Swift SDK runs Zembed natively on macOS 14 and iOS 17, with Swift 6 and Xcode 16.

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

**Other libraries need a local build.** Run `tools/host.sh swift` in a checkout with one of the images below in `ZEMBED_IMAGE`, then add `bindings/swift` as a local package.

|Image|Links|
|---|---|
|`esnext`|The default library|
|`web`|The Web library, such as `TextEncoder`|
|`node`|The Node library, which includes `web`|
|`node-intl`|Any image with `-intl` adds `Intl` and `Temporal`|

**Runs and actions.** A run returns a `Run` or throws a `RunError` with the output before the stop. An action takes `Json` or a `Decodable` input and throws `ToolError` to reject the call.

**Example: quote a price with shipping.** One tool holds both actions, and the script calls them in parallel.

```swift
// Register two actions on one tool, then await the run.
import Zembed

let runtime = try await Runtime.with(
  // [!code highlight:3]
  tool("market")
    .action("price") { _, _ in 40 }
    .action("shipping") { _, _ in 2 }
)

let run = try await runtime.js.exec(
  """
  const [price, shipping] = await Promise.all([
    tools.market.price(),
    tools.market.shipping(),
  ])
  text(price + shipping)
  """)

precondition(run.output == [.text("42")])
runtime.close()
```

The script prints `42`. `runtime.close()` stops any remaining runs.

```sh
# Build the xcframework, then run the runtime example from the zembed checkout.
tools/host.sh swift
swift run --package-path bindings/swift RuntimeExample
```

> **More programs**
>
> The [session example](https://github.com/wevm/zembed/blob/main/bindings/swift/Examples/Session/main.swift) restores a waiting turn. The [cell example](https://github.com/wevm/zembed/blob/main/bindings/swift/Examples/Cell/main.swift) settles a call by hand.
