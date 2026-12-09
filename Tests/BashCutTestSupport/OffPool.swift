import Foundation

public extension TestFixtures {
    /// Runs a blocking read (an `AVAssetReader` loop, an `AVAudioFile` read) on its own dispatch queue so it never
    /// holds a cooperative-pool thread. With many suites decoding at once, reads blocked on the pool waited on
    /// CoreMedia's shared offline audio threads while the async work they needed had no thread left, and the whole
    /// test process hung at 0 % CPU (#737). Engine code uses `BlockingIO` for the same reason.
    static func offPool<T: Sendable>(_ body: sending @escaping () throws -> T) async throws -> T {
        let work = OffPoolWork(body)
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
            offPoolQueue.addOperation { continuation.resume(with: Result { try work.body() }) }
        }
    }
}

/// At most one read per core, like the engine's `MediaGate.reads`: hundreds of CoreMedia readers at once stall.
private let offPoolQueue: OperationQueue = {
    let queue = OperationQueue()
    queue.name = "app.bashcut.tests.blocking"
    queue.qualityOfService = .userInitiated
    queue.maxConcurrentOperationCount = max(2, ProcessInfo.processInfo.activeProcessorCount)
    return queue
}()

private final class OffPoolWork<T>: @unchecked Sendable {
    let body: () throws -> T
    init(_ body: @escaping () throws -> T) { self.body = body }
}
