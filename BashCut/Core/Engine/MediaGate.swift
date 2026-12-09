import Foundation
import os

/// Caps how many CoreMedia pipelines run at once. Waiters suspend; they never block a thread.
///
/// With a hundred or more readers and exports at once (a full parallel test run, a large batch), AVFoundation's
/// shared offline audio and decode threads stop making progress: every `copyNextSampleBuffer` waits and the process
/// sits at 0 % CPU (#737). The cooperative pool used to hide this by running at most one blocked read per core; with
/// reads moved to `BlockingIO`, these gates keep a bound explicitly. Wider gates (one read per core, an export per
/// two cores) still starved the decoders on a 10-core Mac: the compositor got no source frame in time.
public final class MediaGate: Sendable {
    /// Blocking reads run through `BlockingIO`.
    public static let reads = MediaGate(width: max(2, ProcessInfo.processInfo.activeProcessorCount / 2))
    /// Whole exports, each a reader, a writer and their encoders and decoders.
    public static let exports = MediaGate(width: max(2, ProcessInfo.processInfo.activeProcessorCount / 4))

    public let width: Int
    private struct State {
        var running = 0
        var waiters: [(id: UInt64, continuation: CheckedContinuation<Void, Error>)] = []
        var nextID: UInt64 = 0
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    public init(width: Int) { self.width = max(1, width) }

    /// Waits for a free slot; throws `CancellationError` if the task is cancelled while it waits.
    public func acquire() async throws {
        let id: UInt64 = state.withLock {
            $0.nextID += 1
            return $0.nextID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let admitted: Bool = state.withLock { [width] in
                    if $0.running < width {
                        $0.running += 1
                        return true
                    }
                    $0.waiters.append((id, continuation))
                    return false
                }
                if admitted { continuation.resume() }
            }
        } onCancel: {
            let waiting: CheckedContinuation<Void, Error>? = state.withLock {
                guard let index = $0.waiters.firstIndex(where: { $0.id == id }) else { return nil }
                return $0.waiters.remove(at: index).continuation
            }
            waiting?.resume(throwing: CancellationError())
        }
    }

    /// Frees a slot taken by `acquire`, handing it to the longest waiter.
    public func release() {
        let next: CheckedContinuation<Void, Error>? = state.withLock {
            guard !$0.waiters.isEmpty else {
                $0.running -= 1
                return nil
            }
            return $0.waiters.removeFirst().continuation
        }
        next?.resume()
    }
}
