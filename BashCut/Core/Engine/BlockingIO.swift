import Foundation

/// Runs synchronous media work that can block for a long time (an `AVAssetReader`'s `copyNextSampleBuffer`, an
/// `AVAudioFile` read) on its own dispatch queue instead of the Swift cooperative pool.
///
/// The cooperative pool has one thread per core. Reads that block there wait on CoreMedia's shared offline audio and
/// decode threads, and with enough of them at once (a parallel test run, several imports and an export) every pool
/// thread is blocked while the async work that would let those reads finish never gets a thread: the process hangs
/// at 0 % CPU (#737). A blocking read awaits `run` and the pool thread is free while it waits;
/// `MediaGate.reads` bounds how many run at once.
public enum BlockingIO {
    /// Cancellation of the awaiting task, for the blocking body to check: `Task.isCancelled` is always false on the
    /// dispatch queue.
    public final class Cancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        public var isCancelled: Bool { lock.withLock { cancelled } }

        /// Throws `CancellationError` once the awaiting task is cancelled.
        public func check() throws {
            if isCancelled { throw CancellationError() }
        }

        fileprivate func cancel() { lock.withLock { cancelled = true } }
    }

    private static let queue = DispatchQueue(
        label: "app.bashcut.blocking-io", qos: .userInitiated, attributes: .concurrent)

    /// Runs `body` on the blocking-work queue and returns its result; the caller's pool thread is free meanwhile.
    public static func run<T: Sendable>(
        _ body: sending @escaping (Cancellation) throws -> T
    ) async throws -> T {
        let cancellation = Cancellation()
        let work = Work(body)
        try await MediaGate.reads.acquire()
        defer { MediaGate.reads.release() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
                queue.async {
                    continuation.resume(with: Result { try work.body(cancellation) })
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    /// Hands objects that are safe to use from any thread but not marked `Sendable` (an `AVAsset`, an `AVAudioMix`
    /// that is not changed after it is built) to a blocking body.
    public struct Unchecked<Value>: @unchecked Sendable {
        public let value: Value
        public init(_ value: Value) { self.value = value }
    }

    /// Carries the body to the queue; only that queue calls it, once.
    private final class Work<T>: @unchecked Sendable {
        let body: (Cancellation) throws -> T
        init(_ body: @escaping (Cancellation) throws -> T) { self.body = body }
    }
}
