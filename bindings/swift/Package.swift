// swift-tools-version:6.0
import PackageDescription

// Zembed for Swift: the runtime core as a static library, driven through its C ABI
// (include/zembed.h) as the Rust and TypeScript SDKs drive the same rules. `blood/tools/host.sh swift`
// writes the library to `blood-out/swift` first. Linux has no xcframeworks, so a checkout links the
// library itself there, through the module map in `Sources/CZembed`. The released package serves
// Apple systems alone.
#if os(Linux)
let core: Target = .systemLibrary(name: "CZembed", path: "Sources/CZembed")
let linked: [LinkerSetting] = [
  .unsafeFlags(["-L\(Context.packageDirectory)/../../blood-out/swift"])
]
#else
let core: Target = .binaryTarget(
  name: "CZembed", path: "../../blood-out/swift/Zembed.xcframework")
let linked: [LinkerSetting] = []
#endif

let package = Package(
  name: "Zembed",
  platforms: [.macOS(.v14), .iOS(.v17)],
  products: [.library(name: "Zembed", targets: ["Zembed"])],
  targets: [
    core,
    .target(name: "Zembed", dependencies: ["CZembed"], linkerSettings: linked),
    // The transcript host of tests/sdk/parity.ts, which no product exports.
    .executableTarget(name: "Parity", dependencies: ["Zembed"], path: "Tests/Parity"),
    .executableTarget(name: "Approve", dependencies: ["Zembed"], path: "Examples/Approve"),
    .executableTarget(name: "Receipts", dependencies: ["Zembed"], path: "Examples/Receipts"),
    .executableTarget(name: "Cell", dependencies: ["Zembed"], path: "Examples/Cell"),
    .executableTarget(name: "Checkpoint", dependencies: ["Zembed"], path: "Examples/Checkpoint"),
    .executableTarget(name: "Declarations", dependencies: ["Zembed"], path: "Examples/Declarations"),
    .executableTarget(name: "Defaults", dependencies: ["Zembed"], path: "Examples/Defaults"),
    .executableTarget(name: "Deterministic", dependencies: ["Zembed"], path: "Examples/Deterministic"),
    .executableTarget(name: "Events", dependencies: ["Zembed"], path: "Examples/Events"),
    .executableTarget(name: "Files", dependencies: ["Zembed"], path: "Examples/Files"),
    .executableTarget(name: "Images", dependencies: ["Zembed"], path: "Examples/Images"),
    .executableTarget(name: "Inputs", dependencies: ["Zembed"], path: "Examples/Inputs"),
    .executableTarget(name: "Locales", dependencies: ["Zembed"], path: "Examples/Locales"),
    .executableTarget(name: "Loop", dependencies: ["Zembed"], path: "Examples/Loop"),
    .executableTarget(name: "Network", dependencies: ["Zembed"], path: "Examples/Network"),
    .executableTarget(name: "Search", dependencies: ["Zembed"], path: "Examples/Search"),
    .executableTarget(name: "Replay", dependencies: ["Zembed"], path: "Examples/Replay"),
    .executableTarget(name: "RuntimeExample", dependencies: ["Zembed"], path: "Examples/Runtime"),
    .executableTarget(name: "SessionExample", dependencies: ["Zembed"], path: "Examples/Session"),
    .executableTarget(name: "Shipping", dependencies: ["Zembed"], path: "Examples/Shipping"),
    .executableTarget(name: "StoreExample", dependencies: ["Zembed"], path: "Examples/Store"),
    .executableTarget(name: "Hands", dependencies: ["Zembed"], path: "Examples/Hands"),
    .executableTarget(name: "Tools", dependencies: ["Zembed"], path: "Examples/Tools"),
    .executableTarget(name: "Upgrade", dependencies: ["Zembed"], path: "Examples/Upgrade"),
    .executableTarget(name: "Shell", dependencies: ["Zembed"], path: "Examples/Shell"),
    .executableTarget(name: "Inspect", dependencies: ["Zembed"], path: "Examples/Inspect"),
    .executableTarget(name: "Budget", dependencies: ["Zembed"], path: "Examples/Budget"),
    .executableTarget(name: "PythonExample", dependencies: ["Zembed"], path: "Examples/Python"),
    .executableTarget(name: "Pandas", dependencies: ["Zembed"], path: "Examples/Pandas"),
    .executableTarget(name: "Persist", dependencies: ["Zembed"], path: "Examples/Persist"),
    .executableTarget(name: "Providers", dependencies: ["Zembed"], path: "Examples/Providers"),
    .testTarget(name: "ZembedTests", dependencies: ["Zembed"]),
  ]
)
