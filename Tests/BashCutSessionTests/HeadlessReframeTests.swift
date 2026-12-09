import BashCutAutomation
import BashCutEngine
import BashCutProject
import BashCutServices
import BashCutStorage
import BashCutTestSupport
import Foundation
import Testing

@testable import BashCutSession

/// `clip.reframe --subject-by-speaker` (#785) headless: generated files with stored face boxes (two people in every
/// picture) and a podcast sound whose transcript labels two speakers; no provider runs, since the boxes are stored.
@MainActor struct HeadlessReframeTests {
    @Test("subject by speaker: cuts at the transcript's speaker changes, minHold respected, one undo step")
    func speakerCuts() async throws {
        let folder = try TestFixtures.temporaryDirectory("bashcut-reframe")
        defer { try? FileManager.default.removeItem(at: folder) }
        // The camera file only needs content for its cache key; its size and boxes are given.
        let camera = folder.appendingPathComponent("cam.mov")
        try Data("generated camera".utf8).write(to: camera)
        let sound = folder.appendingPathComponent("talk.wav")
        try TestFixtures.writeTone(to: sound, seconds: 10)
        let boxes = MediaSubjects(samples: (0..<20).map { index in
            MediaSubjects.Sample(seconds: Double(index) / 2, faces: [
                MediaSubjects.Box(x: 0.2, y: 0.3, width: 0.1, height: 0.2, confidence: 0.9),
                MediaSubjects.Box(x: 0.7, y: 0.3, width: 0.1, height: 0.2, confidence: 0.9),
            ])
        }, step: 0.5)
        let key = try ProjectSession.subjectsKey(camera)
        var record = boxes.json.object
        record["key"] = .string(key)
        record["version"] = .integer(1)
        try ProjectCache.store(JSONValue.object(record), .subjects, key: key, projectRoot: folder)
        // Host A to 2 s, a 0.2 s "yeah" from the guest, host to 5 s, the guest to 8 s.
        let transcript = SourceTranscript(
            key: try SourceTranscript.cacheKey(for: sound), language: "en", provider: [:],
            transcribedAt: "2026-12-09T00:00:00Z", phrases: [],
            words: [
                .init(text: "welcome", start: 0.1, end: 1.9, speaker: "host"),
                .init(text: "yeah", start: 2.0, end: 2.2, speaker: "guest"),
                .init(text: "so", start: 2.3, end: 4.9, speaker: "host"),
                .init(text: "right", start: 5.0, end: 8.0, speaker: "guest"),
            ])
        try ProjectCache.store(transcript, .transcripts, key: transcript.key, projectRoot: folder)
        let fps = FrameRate(30, 1)
        var project = Project(name: "Podcast", fps: fps)
        project["format"] = .object(["width": .integer(1080), "height": .integer(1920), "fps": fps.json])
        project = try project.applying(.group(label: "Fixture", author: .user, ops: [
            .addMedia(Media(fields: [
                "id": .string("cam"), "kind": .string("video"), "path": .string("cam.mov"), "fps": fps.json,
                "frames": .integer(300), "width": .integer(1920), "height": .integer(1080),
            ])),
            .addMedia(Media(fields: [
                "id": .string("talk"), "kind": .string("audio"), "path": .string("talk.wav"), "fps": fps.json,
                "frames": .integer(300),
            ])),
            .insert(track: "v1", item: Item(id: "shot", media: "cam", at: 0, duration: 270)),
            .insert(track: "a1", item: Item(id: "voice", media: "talk", at: 0, duration: 270)),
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
        let base = session.project.revision
        let started = await call("clip.reframe", [
            "item": .string("shot"), "subjectBySpeaker": .bool(true), "speakers": .string("host=left,guest=right"),
            "minHold": .number(1), "baseRev": .integer(base),
        ])
        let job = try #require(started.result?.object["job"]?.string, "\(String(describing: started.error))")
        let waited = await call("jobs.wait", ["job": .string(job), "done": .bool(true), "timeout": .integer(30)])
        let finished = try #require(waited.result?.object["job"]?.object, "\(String(describing: waited.error))")
        let result = try #require(finished["result"]?.object, "\(finished)")
        #expect(result["applied"] == .string("reframe"))
        #expect(result["measured"] == .bool(false))
        #expect(result["preview"] == .null)
        let segments = result["segments"]?.array ?? []
        // Host from 0; the guest's 0.2 s at frame 60 is under minHold; the guest from frame 150 (5 s).
        #expect(segments.map { $0.object["frame"] } == [.integer(0), .integer(150)])
        #expect(segments.map { $0.object["speaker"] } == [.string("host"), .string("guest")])
        let shot = try #require(session.project.tracks.flatMap(\.items).first { $0.id == "shot" })
        let pan = shot.motion?.keys["pan"] ?? []
        #expect(pan.map(\.frame) == [0, 150])
        #expect(result["rev"] == .integer(base + 1))

        let undone = await call("timeline.undo", ["baseRev": .integer(base + 1)])
        #expect(undone.error == nil)
        #expect(session.project.tracks.flatMap(\.items).first { $0.id == "shot" }?.motion?.keys["pan"] == nil)

        let unmapped = await call("clip.reframe", [
            "item": .string("shot"), "subjectBySpeaker": .bool(true), "baseRev": .integer(session.project.revision),
        ])
        #expect(unmapped.error?.message.contains("speakers") == true)
    }
}
