import Foundation
import Testing

@testable import BashCutProject

@Suite("Tool runner: drained streams, time limits and process groups")
struct ToolRunnerTests {
    private let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("tool-runner-tests-\(UUID().uuidString)", isDirectory: true)

    /// A generated shell script in a private temporary folder.
    private func script(_ body: String) throws -> String {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("\(UUID().uuidString).sh")
        try Data("#!/bin/sh\n\(body)\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url.path
    }

    private static let megabyteToStderr = "/usr/bin/head -c 1048576 /dev/zero | /usr/bin/tr '\\\\0' e >&2"

    @Test func largeStderrBeforeStdoutDoesNotBlock() async throws {
        let tool = try script("\(Self.megabyteToStderr)\nprintf x")
        // A blocked pipe ends in the timeout, not an exit; no wall-clock bound, which a loaded run can exceed (#727).
        let result = try await ToolRunner.run(tool, timeout: 120)
        #expect(result.ending == .exited)
        #expect(result.succeeded)
        #expect(result.outputText == "x")
        #expect(result.error.count == 1_048_576)
        try? FileManager.default.removeItem(at: folder)
    }

    @Test func largeStderrAndFailureKeepStatus() async throws {
        let tool = try script("\(Self.megabyteToStderr)\nexit 1")
        let result = try await ToolRunner.run(tool, timeout: 120)
        #expect(result.ending == .exited)
        #expect(result.status == 1)
        #expect(result.error.count == 1_048_576)
        try? FileManager.default.removeItem(at: folder)
    }

    @Test func blockingRunDrainsAndCapsOutput() throws {
        let tool = try script("\(Self.megabyteToStderr)\nexit 3")
        let result = try ToolRunner.runBlocking(tool, timeout: 10, outputLimit: 4_096)
        #expect(!result.succeeded)
        #expect(result.error.count <= 4_096)
        #expect([.exited, .outputLimit].contains(result.ending))
        try? FileManager.default.removeItem(at: folder)
    }

    @Test func timeoutStopsTheChild() async throws {
        // A generous limit: under a full parallel test run the shell can take seconds to start and print.
        let tool = try script("printf started\nsleep 60")
        let start = Date()
        let result = try await ToolRunner.run(tool, timeout: 8)
        #expect(Date().timeIntervalSince(start) < 20)
        #expect(result.ending == .timedOut)
        #expect(result.outputText == "started")
        #expect(result.failureDetail().contains("timed out"))
        try? FileManager.default.removeItem(at: folder)
    }

    @Test func blockingTimeoutStopsTheChild() throws {
        let tool = try script("sleep 30")
        let start = Date()
        let result = try ToolRunner.runBlocking(tool, timeout: 0.3)
        #expect(Date().timeIntervalSince(start) < 5)
        #expect(result.ending == .timedOut)
        try? FileManager.default.removeItem(at: folder)
    }

    @Test func backgroundGrandchildHoldingStdoutDoesNotHold() async throws {
        // The grandchild outlives the whole test (120 s) and the time limit is far above any loaded run's pace, so
        // a runner that waited for the grandchild's stdout would hit the limit and fail `succeeded`; no tight
        // wall-clock bound is needed to tell the two apart.
        let tool = try script("sleep 120 &\nprintf done")
        let start = Date()
        let result = try await ToolRunner.run(tool, timeout: 60)
        #expect(Date().timeIntervalSince(start) < 55)
        #expect(result.succeeded)
        #expect(result.outputText == "done")
        try? FileManager.default.removeItem(at: folder)
    }

    @Test func mergedStreamsShareOneOutput() async throws {
        let tool = try script("printf out\nprintf err >&2")
        let result = try await ToolRunner.run(tool, timeout: 10, mergesError: true)
        #expect(result.outputText == "outerr")
        #expect(result.error.isEmpty)
        try? FileManager.default.removeItem(at: folder)
    }

    @Test func passesEnvironmentAndDirectory() async throws {
        let tool = try script("printf '%s:' \"$GREETING\"\npwd")
        let result = try await ToolRunner.run(
            tool, environment: ["GREETING": "hi"], directory: URL(fileURLWithPath: "/private/tmp"), timeout: 10)
        #expect(result.outputText.trimmingCharacters(in: .whitespacesAndNewlines) == "hi:/private/tmp")
        try? FileManager.default.removeItem(at: folder)
    }

    @Test func missingToolThrows() async {
        await #expect(throws: ProjectError.self) {
            _ = try await ToolRunner.run("/nonexistent/tool-\(UUID().uuidString)", timeout: 1)
        }
    }
}
