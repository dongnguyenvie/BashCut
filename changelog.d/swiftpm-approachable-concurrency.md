- **`swift build` and `swift test` check the app, CLI, MCP, core plugin providers and tests under Xcode's
  concurrency rules.** `Configs/Base.xcconfig` sets `SWIFT_APPROACHABLE_CONCURRENCY`, which in Swift 6 adds the
  upcoming features `InferIsolatedConformances` and `NonisolatedNonsendingByDefault` to the targets Xcode compiles
  itself; `Package.swift` now enables the same two on the same targets, so `scripts/verify.sh` no longer compiles
  them under looser rules. Library targets keep the rules they already had in both build systems.
