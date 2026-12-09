import Foundation

/// Caps how many CoreMedia pipelines run at once. Waiters suspend; they never block a thread.
///
/// With a hundred or more readers and exports at once (a full parallel test run, a large batch), AVFoundation's
/// shared offline audio and decode threads stop making progress: every `copyNextSampleBuffer` waits and the process
/// sits at 0 % CPU (#737). The cooperative pool used to hide this by running at most one blocked read per core; with
/// reads moved to `BlockingIO`, these gates keep a bound explicitly. Wider gates (one read per core, an export per
/// two cores) still starved the decoders on a 10-core Mac: the compositor got no source frame in time.
public final class MediaGate: @unchecked Sendable {
    /// Blocking reads run through `BlockingIO`.
    public static let reads = MediaGate(width: max(2, ProcessInfo.processInfo.activeProcessorCount / 2))
    /// Whole exports, each a reader, a writer and their encoders and decoders.
    public static let exports = MediaGate(width: max(2, ProcessInfo.processInfo.activeProcessorCount / 4))

    public let width: Int
    private let lock = NSLock()
    private var running = 0
    private var waiters: [(id: UInt64, continuation: CheckedContinuation<Void, Error>)] = []
    private var nextID: UInt64 = 0

    public init(width: Int) { self.width = max(1, width) }

    /// Waits for a free slot; throws `CancellationError` if the task is cancelled while it waits.
    public func acquire() async throws {
        let id: UInt64 = lock.withLock {
            nextID += 1
            return nextID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let admitted: Bool = lock.withLock {
                    if running < width {
                        running += 1
                        return true
                    }
                    waiters.append((id, continuation))
                    return false
                }
                if admitted { continuation.resume() }
            }
        } onCancel: {
            let waiting: CheckedContinuation<Void, Error>? = lock.withLock {
                guard let index = waiters.firstIndex(where: { $0.id == id }) else { return nil }
                return waiters.remove(at: index).continuation
            }
            waiting?.resume(throwing: CancellationError())
        }
    }

    /// Frees a slot taken by `acquire`, handing it to the longest waiter.
    public func release() {
        let next: CheckedContinuation<Void, Error>? = lock.withLock {
            guard !waiters.isEmpty else {
                running -= 1
                return nil
            }
            return waiters.removeFirst().continuation
        }
        next?.resume()
    }
}
