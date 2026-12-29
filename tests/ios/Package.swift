// swift-tools-version:5.10
// Tests the platform-neutral part of resources/ios/Sources on macOS with
// `swift test`. Code inside #if os(iOS) is compiled by the example app's build.
import PackageDescription

let package = Package(
    name: "OfflineSync",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "OfflineSync"),
        .testTarget(name: "OfflineSyncTests", dependencies: ["OfflineSync"], resources: [.copy("Fixtures")]),
    ]
)
