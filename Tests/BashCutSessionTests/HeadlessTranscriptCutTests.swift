import BashCutAutomation
import BashCutEngine
import BashCutProject
import BashCutServices
import BashCutStorage
import BashCutTestSupport
import Foundation
import Testing

@testable import BashCutSession

/// `transcript.cut` (#784) headless, on a generated tone with a stored transcript: the dry run plans the same ranges
/// and duration as the edit, which is one undo step.
@MainActor struct HeadlessTranscriptCutTests {
    @Test("transcript cut: dry run matches the edit through trim and speed; one undo restores the timeline")
    func dryRunParity() async throws {
        let folder = try TestFixtures.temporaryDirectory("bashcut-transcript-cut")
        defer { try? FileManager.default.removeItem(at: folder) }
        let sound = folder.appendingPathComponent("talk.wav")
        try TestFixtures.writeTone(to: sound, seconds: 10)
        let record = SourceTranscript(
            key: try SourceTranscript.cacheKey(for: sound), language: "en", provider: [:],
            transcribedAt: "2026-12-09T00:00:00Z", phrases: [],
            words: [
                .init(text: "one", start: 1.0, end: 1.4), .init(text: "um", start: 2.0, end: 2.4),
                .init(text: "uh", start: 2.6, end: 3.0), .init(text: "two", start: 3.4, end: 4.0),
            ])
        try ProjectCache.store(record, .transcripts, key: record.key, projectRoot: folder)
        // 30 fps; the clip plays source 1…7 s at 2× on frames 0…90.
        var clip = Item(id: "talk", media: "m", at: 0, duration: 90, sourceIn: 30)
        clip["speed"] = .number(2)
        let media = Media(fields: [
            "id": .string("m"), "kind": .string("audio"), "path": .string("talk.wav"),
            "fps": .array([.integer(30), .integer(1)]), "frames": .integer(300),
        ])
        let project = try Project(name: "Cut", fps: FrameRate(30, 1)).applying(.group(label: "Fixture", author: .user, ops: [
            .addMedia(media), .insert(track: "a1", item: clip),
        ])).project
        let file = folder.appendingPathComponent(ProjectStorage.projectFileName)
        try project.data().write(to: file)

        let host = HeadlessSessionHost(settings: SessionSettings(agentsCanEdit: true, agentActionsAutoApproved: false))
        let session = try await ProjectSession.open(
            file, host: host, engine: AVFoundationRenderEngine(), registry: CommandRegistry(host: .headless))
        defer { session.releaseLock(); withExtendedLifetime(host) {} }
        session.registerCommands(on: session.registry)
        let token = session.registry.issueToken(author: .claude)
        func call(_ method: String, _ params: [String: JSONValue] = [:]) async -> RPCResponse {
            await session.registry.handle(RPCRequest(method: method, params: params, token: token))
        }
        let heard = await call("transcript.words", ["heard": .bool(true)]).result?.object["words"]?.array
        #expect(heard?.map { $0.object["at"] } == [.integer(0), .integer(15), .integer(24), .integer(36)])
        let base = JSONValue.integer(session.project.revision)
        let params: [String: JSONValue] = ["words": .string("1-2"), "pad": .integer(2), "baseRev": base]
        let dry = try #require(await call("transcript.cut", params.merging(["dryRun": .bool(true)]) { $1 }).result?.object)
        #expect(session.project.revision == base.int)
        let expected: JSONValue = .array([.object([
            "from": .integer(13), "to": .integer(32), "frames": .integer(19), "seconds": .number(0.633),
            "words": .array([.integer(1), .integer(2)]), "ids": .array([.string("m:1"), .string("m:2")]),
            "text": .string("um uh"),
        ])])
        #expect(dry["ranges"] == expected)
        #expect(dry["duration"] == .integer(71))

        let applied = await call("transcript.cut", params)
        let result = try #require(applied.result?.object, "\(String(describing: applied.error))")
        #expect(result["ranges"] == dry["ranges"])
        #expect(result["duration"] == dry["duration"])
        let revision = try #require(result["rev"]?.int)
        #expect(revision == (base.int ?? 0) + 1)
        #expect(session.project.duration == 71)
        let after = await call("transcript.words", ["heard": .bool(true)]).result?.object["words"]?.array
        #expect(after?.compactMap { $0.object["text"]?.string } == ["one", "two"])

        #expect(await call("transcript.cut", params).error?.category == .staleRevision)
        #expect(await call("timeline.undo", ["baseRev": .integer(revision)]).error == nil)
        #expect(session.project.duration == 90)
    }

    @Test("Word indices read as lists and ranges; anything else is refused")
    func indices() throws {
        #expect(try ProjectSession.wordIndices("3, 5,7-9") == [3, 5, 7, 8, 9])
        #expect(try ProjectSession.wordIndices("") == [])
        #expect(throws: RPCFailure.self) { try ProjectSession.wordIndices("a") }
        #expect(throws: RPCFailure.self) { try ProjectSession.wordIndices("5-3") }
    }
}
