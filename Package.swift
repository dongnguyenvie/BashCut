// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "BashCut",
    platforms: [.macOS(.v14)],
    // Single source of truth for targets: the Xcode project (project.yml) links these library products
    // instead of declaring its own copies of the core modules.
    products: [.executable(name: "BashCutApp", targets: ["BashCut"]),
               .executable(name: "bashcut", targets: ["BashCutCLI"]),
               .executable(name: "bashcut-mcp", targets: ["BashCutMCP"]),
               .executable(name: "bashcut-headless", targets: ["BashCutHeadless"]),
               // Core plugin copied into BashCut.app/Contents/Resources/Plugins/bashcut.audio-analysis/bin/bashcut-audio-analysis.
               .executable(name: "bashcut-audio-analysis", targets: ["bashcut-audio-analysis"]),
               .library(name: "BashCutAudioAnalysis", targets: ["BashCutAudioAnalysis"]),
               // Core plugin copied into BashCut.app/Contents/Resources/Plugins/bashcut.vision/bin/bashcut-vision.
               .executable(name: "bashcut-vision", targets: ["bashcut-vision"]),
               .library(name: "BashCutVisionAnalysis", targets: ["BashCutVisionAnalysis"]),
               .library(name: "BashCutEngine", targets: ["BashCutEngine"]),
               .library(name: "BashCutStorage", targets: ["BashCutStorage"]),
               .library(name: "BashCutAutomation", targets: ["BashCutAutomation"]),
               .library(name: "BashCutAgent", targets: ["BashCutAgent"]),
               .library(name: "BashCutPlugins", targets: ["BashCutPlugins"]),
               .library(name: "BashCutServices", targets: ["BashCutServices"]),
               .library(name: "BashCutEditor", targets: ["BashCutEditor"]),
               .library(name: "BashCutSession", targets: ["BashCutSession"]),
               .library(name: "BashCutTestSupport", targets: ["BashCutTestSupport"])],
    dependencies: [.package(path: "Packages/BashCutCore"),
                   .package(url: "https://github.com/pointfreeco/swift-snapshot-testing", from: "1.17.0"),
                   .package(url: "https://github.com/migueldeicaza/SwiftTerm", exact: "1.20.0"),
                   .package(url: "https://github.com/apple/swift-argument-parser", from: "1.5.0"),
                   .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", exact: "0.12.1")],
    targets: [
        .target(name: "BashCutEngine", dependencies: [.product(name: "BashCutProject", package: "BashCutCore")],
                path: "BashCut/Core/Engine",
                // The Transitions panel's preview stills (scripts/make-transition-samples.py), about 9 KB.
                resources: [.copy("TransitionSamples")]),
        .target(name: "BashCutStorage", dependencies: [.product(name: "BashCutProject", package: "BashCutCore")],
                path: "BashCut/Core/Storage"),
        .target(name: "BashCutAutomation", dependencies: [.product(name: "BashCutProject", package: "BashCutCore")],
                path: "BashCut/Core/Automation"),
        .target(name: "BashCutAgent", dependencies: [.product(name: "BashCutProject", package: "BashCutCore"),
            .product(name: "BashCutPlugin", package: "BashCutCore")], path: "BashCut/Core/Agent"),
        .target(name: "BashCutPlugins", dependencies: [.product(name: "BashCutProject", package: "BashCutCore"),
            .product(name: "BashCutPlugin", package: "BashCutCore")], path: "BashCut/Core/Plugins"),
        .target(name: "BashCutServices", dependencies: ["BashCutEngine", "BashCutPlugins", "BashCutAutomation", "BashCutStorage",
            .product(name: "BashCutImport", package: "BashCutCore"),
            .product(name: "BashCutProject", package: "BashCutCore"),
            .product(name: "BashCutInterchange", package: "BashCutCore"),
            .product(name: "BashCutPlugin", package: "BashCutCore")], path: "BashCut/Core/Services"),
        // The UI-free logic of ProjectDocument's command handlers (#695): what reads only the project, the arguments
        // and project files. The app's ProjectDocument+<Area>.swift keeps state, rendering and commits.
        .target(name: "BashCutEditor", dependencies: ["BashCutEngine", "BashCutAutomation",
            .product(name: "BashCutProject", package: "BashCutCore")], path: "BashCut/Core/Editor"),
        // One open project, hosted by the app or headless (spec 15, #756): history and commits, save, lock, jobs,
        // exports and review state, and the handlers of the commands both hosts run.
        .target(name: "BashCutSession", dependencies: ["BashCutServices", "BashCutEditor", "BashCutAgent", "BashCutAutomation",
            "BashCutStorage", "BashCutEngine", "BashCutPlugins", .product(name: "BashCutProject", package: "BashCutCore"),
            .product(name: "BashCutInterchange", package: "BashCutCore")],
            path: "BashCut/Core/Session"),
        .executableTarget(name: "bashcut-bench", dependencies: ["BashCutEngine",
            .product(name: "BashCutProject", package: "BashCutCore")], path: "Tools/Bench"),
        .executableTarget(name: "bashcut-fixtures", dependencies: ["BashCutTestSupport",
            .product(name: "BashCutProject", package: "BashCutCore")], path: "Tools/Fixtures"),
        .executableTarget(name: "BashCutCLI", dependencies: ["BashCutAutomation", "BashCutAgent",
            .product(name: "ArgumentParser", package: "swift-argument-parser")], path: "CLI"),
        .executableTarget(name: "BashCutMCP", dependencies: ["BashCutAutomation",
            .product(name: "MCP", package: "swift-sdk")], path: "MCPBridge"),
        // Hosts one project session without the app (spec 15 §3.4); bundled beside bashcut in Contents/MacOS.
        .executableTarget(name: "BashCutHeadless", dependencies: ["BashCutSession", "BashCutAutomation", "BashCutEngine",
            "BashCutStorage", .product(name: "BashCutProject", package: "BashCutCore")], path: "Headless"),
        // Core plugins: separate processes like any plugin, built with the app (Plugins/<name>/).
        .target(name: "BashCutAudioAnalysis", path: "Plugins/audio-analysis/Sources/Analysis"),
        .executableTarget(name: "bashcut-audio-analysis", dependencies: ["BashCutAudioAnalysis"],
                          path: "Plugins/audio-analysis/Sources/Provider"),
        .target(name: "BashCutVisionAnalysis", path: "Plugins/vision/Sources/Analysis"),
        .executableTarget(name: "bashcut-vision", dependencies: ["BashCutVisionAnalysis"],
                          path: "Plugins/vision/Sources/Provider"),
        .executableTarget(name: "BashCut", dependencies: [
            "BashCutEngine", "BashCutStorage", "BashCutServices", "BashCutEditor", "BashCutAgent", "BashCutAutomation", "BashCutPlugins",
            "BashCutSession", .product(name: "BashCutProject", package: "BashCutCore"),
            .product(name: "BashCutImport", package: "BashCutCore"),
            .product(name: "BashCutInterchange", package: "BashCutCore"),
            .product(name: "BashCutPlugin", package: "BashCutCore"),
            .product(name: "SwiftTerm", package: "SwiftTerm")], path: "BashCut",
            exclude: ["Core/Engine", "Core/Storage", "Core/Agent", "Core/Automation", "Core/Plugins", "Core/Services", "Core/Editor",
                      "Core/Session",
                      "Info.plist", "BashCut.entitlements", "Helper.entitlements", "Assets.xcassets", "Resources"]),
        // Tests: one target per module plus shared fixtures (generated media, scratch folders, synthetic audio).
        .target(name: "BashCutTestSupport", path: "Tests/BashCutTestSupport"),
        .testTarget(name: "BashCutEngineTests", dependencies: ["BashCutEngine", "BashCutTestSupport",
            .product(name: "BashCutProject", package: "BashCutCore"),
            .product(name: "SnapshotTesting", package: "swift-snapshot-testing")], exclude: ["__Snapshots__"]),
        .testTarget(name: "BashCutStorageTests", dependencies: ["BashCutStorage", "BashCutTestSupport",
            .product(name: "BashCutProject", package: "BashCutCore")]),
        .testTarget(name: "BashCutAutomationTests", dependencies: ["BashCutAutomation", "BashCutAgent", "BashCutEngine", "BashCutTestSupport",
            .product(name: "BashCutProject", package: "BashCutCore")]),
        .testTarget(name: "BashCutAgentTests", dependencies: ["BashCutAgent", "BashCutTestSupport",
            .product(name: "BashCutProject", package: "BashCutCore"), .product(name: "BashCutPlugin", package: "BashCutCore")]),
        .testTarget(name: "BashCutPluginsTests", dependencies: ["BashCutPlugins", "BashCutAgent", "BashCutAutomation", "BashCutTestSupport",
            .product(name: "BashCutProject", package: "BashCutCore"),
            .product(name: "BashCutPlugin", package: "BashCutCore")]),
        .testTarget(name: "BashCutAudioAnalysisTests", dependencies: ["BashCutAudioAnalysis"]),
        .testTarget(name: "BashCutVisionAnalysisTests", dependencies: ["BashCutVisionAnalysis", "BashCutTestSupport"]),
        .testTarget(name: "BashCutServicesTests", dependencies: ["BashCutServices", "BashCutEngine", "BashCutStorage",
            "BashCutAudioAnalysis", "BashCutPlugins",
            "BashCutAutomation", "BashCutTestSupport",
            .product(name: "BashCutProject", package: "BashCutCore"),
            .product(name: "BashCutInterchange", package: "BashCutCore")]),
        .testTarget(name: "BashCutEditorTests", dependencies: ["BashCutEditor", "BashCutAutomation", "BashCutEngine",
            "BashCutTestSupport", .product(name: "BashCutProject", package: "BashCutCore")]),
        .testTarget(name: "BashCutSessionTests", dependencies: ["BashCutSession", "BashCutServices", "BashCutStorage",
            "BashCutAutomation", "BashCutEngine", "BashCutPlugins", "BashCutTestSupport",
            .product(name: "BashCutPlugin", package: "BashCutCore"), .product(name: "BashCutProject", package: "BashCutCore")]),
    ]
)

// Configs/Base.xcconfig sets SWIFT_APPROACHABLE_CONCURRENCY = YES for the sources Xcode compiles as its own targets.
// In the Swift 6 language mode that adds exactly these two upcoming features (Xcode's Swift.xcspec; the other three
// it lists are already part of Swift 6), and default actor isolation stays nonisolated. Every target here, libraries
// included, gets them too (#701), so SwiftPM and Xcode build all sources under the same rules. With
// NonisolatedNonsendingByDefault a nonisolated async function runs on its caller's actor; library functions that do
// heavy work (media analysis, decoding, stills, waveform, QC, export, file I/O) are marked @concurrent so they stay
// off the main actor.
let approachableConcurrency: [SwiftSetting] = [
    .enableUpcomingFeature("InferIsolatedConformances"),
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
]
for target in package.targets {
    target.swiftSettings = (target.swiftSettings ?? []) + approachableConcurrency
}
