import Foundation

/// Waits that end on an event (a condition holding, a callback, a status change), bounded only against a real hang.
/// The bound is long because the full suite runs every test target in parallel, often beside another build, where
/// work that takes milliseconds alone can take tens of seconds (#727). A passing wait returns as soon as its event
/// arrives, so the bound costs nothing; only a wait that would fail anyway runs to it.
public enum TestWait {
    public static let limit: Duration = .seconds(300)

    /// Polls `condition` every 10 ms until it holds or `limit` passes; returns whether it held.
    @MainActor
    public static func until(limit: Duration = limit, _ condition: @MainActor () async -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + limit
        while !(await condition()) {
            guard ContinuousClock.now < deadline else { return false }
            try await Task.sleep(for: .milliseconds(10))
        }
        return true
    }
}
