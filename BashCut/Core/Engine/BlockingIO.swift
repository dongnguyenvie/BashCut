import Foundation
import os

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
    public final class Cancellation: Sendable {
        private let cancelled = OSAllocatedUnfairLock(initialState: false)

        public var isCancelled: Bool { cancelled.withLock { $0 } }

        /// Throws `CancellationError` once the awaiting task is cancelled.
        public func check() throws {
            if isCancelled { throw CancellationError() }
        }

        fileprivate func cancel() { cancelled.withLock { $0 = true } }
    }

    private static let queue = DispatchQueue(
        label: "app.bashcut.blocking-io", qos: .userInitiated, attributes: .concurrent)

    /// Runs `body` on the blocking-work queue and returns its result; the caller's pool thread is free meanwhile.
    public static func run<T: Sendable>(
        _ body: sending @escaping (Cancellation) throws -> T
    ) async throws -> T {
        let cancellation = Cancellation()
        // Only the blocking-work queue calls the body, once.
        nonisolated(unsafe) let body = body
        try await MediaGate.reads.acquire()
        defer { MediaGate.reads.release() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
                queue.async {
                    continuation.resume(with: Result { try body(cancellation) })
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }
}
