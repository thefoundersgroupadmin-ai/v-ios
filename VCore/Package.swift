// swift-tools-version:5.9
import PackageDescription

// V's pure logic (setup links, the answer stream), tested with `swift test` on macOS in CI.
let package = Package(
    name: "VCore",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "VCore", targets: ["VCore"])],
    targets: [.target(name: "VCore"), .testTarget(name: "VCoreTests", dependencies: ["VCore"])]
)
