// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "swift-harness-interop",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "SwiftHarnessInterop", targets: ["SwiftHarnessInterop"]),
        .executable(name: "harness-corpus", targets: ["HarnessCorpus"])
    ],
    targets: [
        .target(name: "SwiftHarnessInterop"),
        // Development tool: converts every transcript in Kando's archive.
        .executableTarget(name: "HarnessCorpus", dependencies: ["SwiftHarnessInterop"]),
        .testTarget(
            name: "SwiftHarnessInteropTests",
            dependencies: ["SwiftHarnessInterop"],
            resources: [.copy("Fixtures")]
        )
    ],
    swiftLanguageModes: [.v5]
)
