import BashCutEditor
import BashCutProject
import BashCutTestSupport
import Foundation
import Testing

/// What a critic's review packet holds (#695): checks, the plan, the digest, what is missing and the files.
struct ReviewPacketTests {
    func json(_ text: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    func project() -> Project {
        var project = Project(name: "Packet", fps: FrameRate(30, 1))
        project.tracks[0].items = [Item(media: "m", at: 0, duration: 60)]
        return project
    }

    @Test("Checks are the kit's generic ones, the plan's and its promise; the plan file gives the length in seconds")
    func checksAndPlan() throws {
        var project = project()
        project["plan"] = try json(#"{"checks":["hook in 2s"],"promise":{"hook":"h","payoff":"p"}}"#)
        let checks = ReviewEdit.packetChecks(project).object
        #expect(checks["generic"] == .array(WorkflowChecklist.genericChecks))
        #expect(checks["plan"] == .array([.string("hook in 2s")]) && checks["promise"]?.object["hook"] == .string("h"))
        #expect(ReviewEdit.packetChecks(self.project()).object["plan"] == .array([]))
        #expect(ReviewEdit.packetPlan(project).object["durationSeconds"] == .number(2))
    }

    @Test("The digest says when there is no earlier round, else what changed since it")
    func digest() {
        let before = project()
        var after = before
        after.tracks[0].items.append(Item(media: "m", at: 60, duration: 30))
        #expect(ReviewEdit.packetDigest(after, since: nil).object["sinceRev"] == .null)
        let digest = ReviewEdit.packetDigest(after, since: (4, [], before)).object
        #expect(digest["sinceRev"] == .integer(4) && digest.count > 1)
    }

    @Test("Not measured lists stale picture and loudness and missing words; measured says stale or the loudness")
    func measured() {
        var project = project()
        project.revision = 7
        let picture = ReviewPicture(revision: 6, interval: 10, samples: [], cuts: [:])
        let loudness = ReviewLoudness(revision: 7, integratedLUFS: -14, truePeakDbTP: -1, loudnessRangeLU: nil)
        let missing = ReviewEdit.notMeasured(project, picture: picture, loudness: loudness, wordSource: "none")
        #expect(missing == ["picture (review measure)", "words (media transcribe or captions)"])
        let measured = ReviewEdit.packetMeasured(project, picture: picture, loudness: loudness, notMeasured: missing).object
        #expect(measured["picture"] == .string("stale") && measured["loudness"]?.object["revision"] == .integer(7))
        #expect(ReviewEdit.packetMeasured(project, picture: nil, loudness: nil, notMeasured: []).object["picture"] == .bool(false))
    }

    @Test("Strategy lists what the plan lacks and the inferred brief fields")
    func strategy() throws {
        var project = project()
        #expect(ReviewEdit.strategyMissing(project).count == 4)
        project["brief"] = try json(#"{"audience":{"value":"x","status":"inferred"},"goal":{"value":"y"}}"#)
        project["plan"] = try json(#"{"mode":"create","promise":{},"sections":[{"id":"s1"}]}"#)
        #expect(ReviewEdit.strategyMissing(project) == ["plan.options (2–3 story options in create mode)"])
        #expect(ReviewEdit.inferredBrief(project) == ["audience"])
        let files = ReviewEdit.strategyFiles(project)
        #expect(files.map(\.0) == ["brief.json", "plan.json", "checks.json"])
        #expect(files[0].1.object["inferred"] == .array([.string("audience")]))
        #expect(ReviewEdit.strategyReadme(revision: 3, missing: []).contains("Missing: nothing"))
        #expect(ReviewEdit.strategyReadme(revision: 3, missing: ["a", "b"]).contains("Missing: a; b"))
    }

    @Test("Packet files are written as sorted JSON and listed after the README")
    func files() throws {
        let folder = try TestFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let written = try ReviewEdit.writePacketFiles([("a.json", .object(["z": .integer(1), "b": .string("x/y")]))], to: folder)
        #expect(written == ["a.json"])
        let text = try String(contentsOf: folder.appendingPathComponent("a.json"), encoding: .utf8)
        #expect(text.contains("\"x/y\"") && text.range(of: "\"b\"")!.lowerBound < text.range(of: "\"z\"")!.lowerBound)
        let result = ReviewEdit.packetResult(folder, revision: 2, point: "process", files: written, extra: ["x": .bool(true)])
        #expect(result.object["files"] == .array([.string("README.md"), .string("a.json")]) && result.object["x"] == .bool(true))
        #expect(ReviewEdit.draftReadme(revision: 2).hasPrefix("# Review packet, revision 2"))
        #expect(ReviewEdit.processReadme(revision: 2).hasPrefix("# Process packet, revision 2"))
    }
}
