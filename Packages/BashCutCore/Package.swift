// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "BashCutCore",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "BashCutProject", targets: ["BashCutProject"]),
        .library(name: "BashCutPlugin", targets: ["BashCutPlugin"]),
        .library(name: "BashCutImport", targets: ["BashCutImport"]),
        .library(name: "BashCutInterchange", targets: ["BashCutInterchange"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-collections", from: "1.1.4")
    ],
    targets: [
        .target(name: "BashCutProject", dependencies: [
            .product(name: "DequeModule", package: "swift-collections")
        ]),
        .target(name: "BashCutPlugin", dependencies: ["BashCutProject"]),
        .target(name: "BashCutImport", dependencies: ["BashCutProject"]),
        .target(name: "BashCutInterchange", dependencies: ["BashCutProject"]),
        // Tests: one target per module; shared project fixtures live in BashCutProjectFixtures.
        .target(name: "BashCutProjectFixtures", dependencies: ["BashCutProject"], path: "Tests/BashCutProjectFixtures"),
        // `swift run -c release bashcut-core-bench`: core edit, validation and history cost at scale.
        .executableTarget(name: "bashcut-core-bench", dependencies: ["BashCutProject"], path: "Benchmarks/CoreBench"),
        .testTarget(name: "BashCutProjectTests", dependencies: ["BashCutProject", "BashCutProjectFixtures"]),
        .testTarget(name: "BashCutPluginTests", dependencies: ["BashCutPlugin", "BashCutProject", "BashCutProjectFixtures"]),
        .testTarget(name: "BashCutImportTests", dependencies: ["BashCutImport", "BashCutProject"]),
        .testTarget(name: "BashCutInterchangeTests", dependencies: ["BashCutInterchange", "BashCutImport", "BashCutProject"]),
    ]
)

// The same upcoming features as the root package (#701): nonisolated async functions run on their caller's actor
// unless marked @concurrent.
for target in package.targets {
    target.swiftSettings = (target.swiftSettings ?? []) + [
        .enableUpcomingFeature("InferIsolatedConformances"),
        .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    ]
}
