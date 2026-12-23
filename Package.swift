// swift-tools-version:6.0
import PackageDescription

// Zembed for Swift, resolved by version from a release tag. Each tagged commit names that
// release's zipped xcframework, which the release workflow writes into the two lines below.
// Between releases they name no release, so depend on a version, not on `main`. A checkout
// builds against its own `zig build swift` through `bindings/swift/Package.swift`.
let xcframework = "https://github.com/wevm/zembed/releases/download/v0.41.9/Zembed-v0.41.9.xcframework.zip"
let checksum = "62eb60524f349a24606229b609236dd16ff6dae79c969c399bc410104d0f3701"

let package = Package(
  name: "Zembed",
  platforms: [.macOS(.v14), .iOS(.v17)],
  products: [.library(name: "Zembed", targets: ["Zembed"])],
  targets: [
    .binaryTarget(name: "CZembed", url: xcframework, checksum: checksum),
    .target(name: "Zembed", dependencies: ["CZembed"], path: "bindings/swift/Sources/Zembed"),
  ]
)
