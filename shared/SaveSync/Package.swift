// swift-tools-version: 5.9
// Only for the tests: run `swift test` here. Each game compiles Sources/ into its app.
import PackageDescription

let package = Package(
    name: "SaveSync",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "SaveSync", path: "Sources"),
        .testTarget(name: "SaveSyncTests", dependencies: ["SaveSync"], path: "Tests"),
    ]
)
