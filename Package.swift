// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "swift-harness-interop",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "SwiftHarnessInterop", targets: ["SwiftHarnessInterop"])
    ],
    targets: [
        .target(name: "SwiftHarnessInterop"),
        .testTarget(
            name: "SwiftHarnessInteropTests",
            dependencies: ["SwiftHarnessInterop"],
            resources: [.copy("Fixtures")]
        )
    ],
    swiftLanguageModes: [.v5]
)
