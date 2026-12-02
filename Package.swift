// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "PlainCore",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "PlainCore", targets: ["PlainCore"])],
    targets: [
        .target(name: "PlainCore", path: "Core"),
        .testTarget(name: "PlainCoreTests", dependencies: ["PlainCore"], path: "Tests/PlainCoreTests")
    ]
)
