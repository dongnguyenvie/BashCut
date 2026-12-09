import BashCutAutomation
import BashCutEditor
import BashCutProject
import BashCutTestSupport
import Foundation
import Testing

/// Voiceover lines of `voice.lines` and plan check (#695): the request, kept takes and their sidecars.
struct PlanVoiceLinesTests {
    func json(_ text: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    func arguments(_ text: String) throws -> CommandArguments {
        CommandArguments(try json(text).object)
    }

    @Test("lines come from the arguments or plan.cut.voiceover, bare strings get ids, only keeps the named lines")
    func request() throws {
        var project = Project(name: "Lines", fps: FrameRate(30, 1))
        project["plan"] = try json(#"{"cut":{"voiceover":[{"id":"intro","text":" Hello  "},"Second line"]}}"#)
        let stored = try PlanVoiceLines.Request(try arguments(#"{"takes":2,"retries":1}"#), project: project)
        #expect(stored.lines.map(\.id) == ["intro", "l2"] && stored.lines.map(\.text) == ["Hello", "Second line"])
        #expect(stored.takes == 2 && stored.retries == 1 && stored.minimum == nil && !stored.force)

        let given = try PlanVoiceLines.Request(
            try arguments(#"{"lines":["a","b","c"],"only":"l3, l1","takes":1,"retries":0,"minSimilarity":0.9,"force":true}"#),
            project: project)
        #expect(given.lines.map(\.id) == ["l1", "l3"] && given.minimum == 0.9 && given.force)

        #expect(throws: RPCFailure.self) {
            try PlanVoiceLines.Request(try arguments(#"{"lines":["a"],"only":"l9","takes":1,"retries":0}"#), project: project)
        }
        #expect(throws: RPCFailure.self) {
            try PlanVoiceLines.Request(try arguments(#"{"lines":["a", "  "],"takes":1,"retries":0}"#), project: project)
        }
        #expect(throws: RPCFailure.self) {
            try PlanVoiceLines.Request(try arguments(#"{"takes":1,"retries":0}"#), project: Project(name: "Empty", fps: FrameRate(30, 1)))
        }
    }

    @Test("Kept takes match the line's text by words, best checked first, and need their audio beside the sidecar")
    func keptTakes() throws {
        let root = try TestFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("voiceover/generated/req1", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func write(_ name: String, text: String, similarity: Double?, audio: Bool = true) throws {
            let take = folder.appendingPathComponent(name)
            if audio { try Data().write(to: take) }
            var fields: [String: JSONValue] = ["voice": .object(["text": .string(text)])]
            if let similarity { fields["check"] = .object(["similarity": .number(similarity)]) }
            try JSONEncoder().encode(JSONValue.object(fields)).write(to: take.appendingPathExtension("json"))
        }
        try write("a.wav", text: "Hello  world", similarity: 0.8)
        try write("b.wav", text: "Hello world", similarity: 0.95)
        try write("c.wav", text: "Hello world", similarity: nil)
        try write("d.wav", text: "Hello world", similarity: 1, audio: false)
        try write("e.wav", text: "Goodbye", similarity: 1)

        let kept = PlanVoiceLines.keptTakes(saying: "Hello\nworld", root: root)
        #expect(kept.map(\.url.lastPathComponent) == ["b.wav", "a.wav", "c.wav"])
        #expect(PlanVoiceLines.normalizedLine("  a \t b\n c ") == "a b c")

        let best = PlanVoiceLines.bestJSON(kept[0].url, sidecar: kept[0].sidecar, root: root).object
        #expect(best["projectPath"] == .string("voiceover/generated/req1/b.wav") && best["similarity"] == .number(0.95))
        #expect(best["seconds"] == .null)

        let sidecar = kept[2].url.appendingPathExtension("json")
        try PlanVoiceLines.addCheck(["similarity": .number(0.7)], to: sidecar)
        let written = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: sidecar)).object
        #expect(written["check"]?.object["similarity"] == .number(0.7) && written["voice"] != nil)
        #expect(PlanVoiceLines.storedWords(kept[0].url, root: root).isEmpty)
    }

    @Test("A take passes its minimum when checked; an unchecked take passes only without one")
    func passes() throws {
        let checked = try json(#"{"check":{"similarity":0.9}}"#)
        #expect(PlanVoiceLines.passes(checked, minimum: 0.85) && !PlanVoiceLines.passes(checked, minimum: 0.95))
        #expect(PlanVoiceLines.passes(checked, minimum: nil))
        #expect(PlanVoiceLines.passes(.object([:]), minimum: nil) && !PlanVoiceLines.passes(.object([:]), minimum: 0.5))
    }

    @Test("Take facts list similarity, missed words and missing words; take media keeps the provenance")
    func takeFactsAndMedia() throws {
        let sidecar = try json(#"""
            {"check":{"similarity":0.8,"unmatched":["xin"]},"generatedBy":{"tool":"tts"},"provenance":null}
            """#)
        #expect(PlanVoiceLines.takeFacts(sidecar, hasWords: false)
            == ["similarity": .number(0.8), "unmatched": .array([.string("xin")]), "words": .bool(false)])
        #expect(PlanVoiceLines.takeFacts(try json(#"{"check":{"similarity":0.5,"unmatched":[]}}"#), hasWords: true)
            == ["similarity": .number(0.5)])
        let media = PlanVoiceLines.takeMedia(path: "voiceover/generated/t.wav", frames: 60, sidecar: sidecar, fps: FrameRate(30, 1))
        #expect(media.fields["kind"] == .string("audio") && media.fields["frames"] == .integer(60))
        #expect(media.fields["generatedBy"] == .object(["tool": .string("tts")]) && media.fields["provenance"] == nil)
    }
}
