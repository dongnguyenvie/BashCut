import BashCutTestSupport
import Foundation
import Testing

@testable import BashCutEngine

/// Blocking media reads run on `BlockingIO`'s queue, so they never hold the cooperative pool (#737).
struct BlockingIOTests {
    @Test("Blocked reads leave the cooperative pool free for other async work", .timeLimit(.minutes(1)))
    func poolStaysFree() async throws {
        let gate = DispatchSemaphore(value: 0)
        let blocked = ProcessInfo.processInfo.activeProcessorCount * 3
        // More blocked bodies than the pool has threads: on the pool these would leave no thread for the task below.
        let readers = Task {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for _ in 0..<blocked {
                    group.addTask { try await BlockingIO.run { _ in gate.wait() } }
                }
                try await group.waitForAll()
            }
        }
        let other = Task { () -> Int in
            try? await Task.sleep(for: .milliseconds(50))
            return 42
        }
        let answer = await other.value
        #expect(answer == 42)
        for _ in 0..<blocked { gate.signal() }
        try await readers.value
    }

    @Test("Many sound decodes at once all finish", .timeLimit(.minutes(1)))
    func manyDecodesFinish() async throws {
        let root = try TestFixtures.temporaryDirectory("blocking-io")
        defer { try? FileManager.default.removeItem(at: root) }
        let tone = root.appendingPathComponent("tone.caf")
        try TestFixtures.writeTone(to: tone, seconds: 1, tone: .init(frequency: 440, amplitude: 0.25))
        let decodes = ProcessInfo.processInfo.activeProcessorCount * 4
        let counts = try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<decodes {
                group.addTask { try await VoiceCloneAudio.decode(tone, from: 0, seconds: 1).count }
            }
            return try await group.reduce(into: [Int]()) { $0.append($1) }
        }
        #expect(counts.count == decodes)
        #expect(counts.allSatisfy { $0 > 0 })
    }

    @Test("Cancelling the awaiting task is seen by the blocking body")
    func cancellation() async throws {
        let started = DispatchSemaphore(value: 0)
        let task = Task {
            try await BlockingIO.run { cancellation in
                started.signal()
                while true {
                    try cancellation.check()
                    Thread.sleep(forTimeInterval: 0.005)
                }
            }
        }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async { started.wait(); done.resume() }
        }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
