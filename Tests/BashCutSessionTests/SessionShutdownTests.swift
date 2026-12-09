import BashCutAutomation
import BashCutEngine
import BashCutProject
import BashCutServices
import BashCutStorage
import Foundation
import Testing

@testable import BashCutSession

/// Spec 15 §3.3: a closing headless session finishes its exports, cancels other jobs and releases the lock.
@MainActor struct SessionShutdownTests {
    @Test("shutDown cancels a non-export job, waits for an export and writes a run log line for each")
    func shutDown() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bashcut-shutdown-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent(ProjectStorage.projectFileName)
        try Project(name: "Shutdown").data().write(to: file)
        let registry = CommandRegistry(host: .headless)
        let host = HeadlessSessionHost(
            settings: SessionSettings(agentsCanEdit: true, agentActionsAutoApproved: false),
            policy: HeadlessPolicy(projectRoot: root), registry: registry)
        let session = try await ProjectSession.open(file, host: host, engine: AVFoundationRenderEngine(), registry: registry)
        defer { withExtendedLifetime(host) {} }

        let other = session.jobs.start("captions.generate", author: .claude) { _ in
            try await Task.sleep(for: .seconds(60))
            return .null
        }
        let release = AsyncStream<Void>.makeStream()
        let export = session.jobs.start(ExportQueue.method, author: .claude) { _ in
            for await _ in release.stream {}
            return .object(["path": .string("render/out.mp4")])
        }
        let closing = Task { await session.shutDown(pollInterval: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(session.jobs.job(export)?.isActive == true)
        #expect(try String(contentsOf: ProjectLocks.lockFile(for: file), encoding: .utf8).contains("finishing-exports"))
        release.continuation.finish()
        await closing.value

        #expect(session.jobs.job(other)?.state == .cancelled)
        #expect(session.jobs.job(export)?.state == .completed)
        let lines = try String(contentsOf: root.appendingPathComponent(".bashcut/run-log.jsonl"), encoding: .utf8)
            .split(separator: "\n").map { try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
        let jobs = lines.filter { $0.object["kind"] == .string("job") }
        #expect(jobs.map { $0.object["method"] } == [.string("captions.generate"), .string(ExportQueue.method)])
        #expect(jobs.map { $0.object["state"] } == [.string("cancelled"), .string("completed")])
        #expect(jobs.last?.object["output"] == .string("render/out.mp4"))
        #expect(ProjectLocks.probe(file) == .free)
    }
}
