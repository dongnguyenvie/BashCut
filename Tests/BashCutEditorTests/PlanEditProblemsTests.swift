import BashCutEditor
import BashCutProject
import Foundation
import Testing

/// The checks plan check runs on its scratch build (#695): fonts, style units, review limits, missing transcripts
/// and the voiceover lines' and graphics' rows.
struct PlanEditProblemsTests {
    func json(_ text: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    /// A title built from list entry `entry` with `style` as its textStyle.
    func title(_ entry: String, style: String) throws -> Item {
        var item = Item(id: "title-\(entry)", at: 0, duration: 30)
        item["text"] = .string("Hello")
        item["textStyle"] = try json(style)
        item[PlanCut.tag] = .string(entry)
        return item
    }

    func project(_ titles: [Item]) -> Project {
        var project = Project(name: "Titles", fps: FrameRate(30, 1))
        project.tracks[2].items = titles
        return project
    }

    @Test("An outline under 1 pt and a plate in pixels warn once per entry and kind; designed values pass")
    func styleProblems() throws {
        let thin = try title("t1", style: #"{"strokeWidth":0.4,"background":{"padding":20,"radius":0.2}}"#)
        let again = try title("t1", style: #"{"strokeWidth":0.5}"#)
        let pill = try title("t2", style: #"{"strokeWidth":3,"background":{"padding":0.3,"radius":0.5},"emphasis":{"plate":{"radius":2}}}"#)
        let emphasis = try title("t3", style: #"{"emphasis":{"plate":{"radius":12}}}"#)
        let problems = PlanEdit.styleProblems(project([thin, again, pill, emphasis]))
        #expect(problems.map { "\($0.entry ?? "")/\($0.id)" } == ["t1/stroke-units", "t1/plate-units", "t3/plate-units"])
        #expect(problems[0].facts["strokeWidth"] == .number(0.4))
        #expect(problems[1].facts == ["background.padding": .number(20)])
        #expect(problems[2].facts == ["emphasis.plate.radius": .number(12)])
        #expect(PlanEdit.plateUnitsLimit == 2)
        var untagged = thin
        untagged[PlanCut.tag] = nil
        #expect(PlanEdit.styleProblems(project([untagged])).isEmpty)
    }

    @Test("A title in a font this Mac lacks is an error; an installed font without a content language passes")
    func fontProblems() throws {
        let missing = try title("t1", style: #"{"font":"BashCutNoSuchFont-Test"}"#)
        let installed = try title("t2", style: #"{"font":"Helvetica"}"#)
        let problems = PlanEdit.fontProblems(project([missing, installed]), contentLanguage: "")
        #expect(problems.map(\.id) == ["font-missing"] && problems.first?.entry == "t1")
        #expect(problems.first?.severity == "error")
    }

    @Test("Review limits the edit reads and nobody set warn with what each accepts; out-of-range plan limits are errors")
    func reviewProblems() throws {
        var project = Project(name: "Review", fps: FrameRate(30, 1))
        project.tracks[0].items = [Item(media: "m", at: 0, duration: 300)]
        let unset = PlanEdit.reviewProblems(nil, built: nil, project: project)
        let warning = try #require(unset.first { $0.id == "review-profile-unset" })
        let keys = warning.facts["unsetLimits"]?.array.compactMap(\.string) ?? []
        #expect(!keys.isEmpty && warning.severity == "warning")
        #expect(warning.facts["accepts"]?.object.keys.sorted() == keys.filter { ReviewProfile.numberKeys[$0] != nil }.sorted())

        let all = Dictionary(uniqueKeysWithValues: ReviewProfile.numberKeys.map { ($0.key, JSONValue.number($0.value.upperBound)) })
        #expect(PlanEdit.reviewProblems(all, built: project, project: project).allSatisfy { $0.id != "review-profile-unset" })
        let invalid = PlanEdit.reviewProblems(["hookSeconds": .number(-1)], built: nil, project: project)
        let error = try #require(invalid.first { $0.id == "review-invalid" })
        #expect(error.severity == "error" && error.detail.hasPrefix("plan.cut.review.hookSeconds"))
    }

    @Test("Speech clips timed by seconds warn once per media without a stored transcript")
    func untranscribed() throws {
        let spec = try PlanCut.decode(try json(#"""
            {"clips":[{"media":"b","from":0,"to":2,"role":"speech"},{"media":"a","from":2,"to":4,"role":"speech"},
             {"media":"a","from":5,"to":6,"role":"speech"},{"media":"c","quote":"hello"},
             {"media":"d","from":0,"to":2,"role":"broll"},{"media":"e","from":0,"to":2}]}
            """#))
        let transcript = SourceTranscript(key: "k", language: "en", provider: [:], transcribedAt: "", phrases: [], words: [])
        let problems = PlanEdit.untranscribedProblems(spec, transcripts: ["b": transcript])
        #expect(problems.map { $0.facts["media"] } == [.string("a")])
        #expect(problems.first?.severity == "warning" && problems.first?.id == "no-transcript")
    }
}

/// Voiceover lines and graphics in plan check: the words heard during each graphic and the lines without words.
struct PlanEditLineFactsTests {
    func project() -> Project {
        var project = Project(name: "Explainer", fps: FrameRate(30, 1), contentLanguage: "vi")
        project.media = [Media(fields: [
            "id": .string("card"), "path": .string("card.mov"), "kind": .string("video"), "fps": FrameRate(30, 1).json,
            "frames": .integer(300), "alpha": .bool(true),
        ])]
        return project
    }

    func take(_ id: String, seconds: Int, words: [(String, Double, Double)]) -> PlanCut.LineTake {
        PlanCut.LineTake(
            media: Media(fields: [
                "id": .string(id), "path": .string("voiceover/generated/x/\(id).wav"), "kind": .string("audio"),
                "fps": FrameRate(30, 1).json, "frames": .integer(seconds * 30),
            ]),
            voice: ["text": .string("text")],
            words: words.map { CaptionWords.Timed(text: $0.0, start: $0.1, end: $0.2) })
    }

    func spec(_ text: String) throws -> PlanCut.Spec {
        try PlanCut.decode(JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)))
    }

    @Test("With words, each graphic lists the voiceover words heard during it, in seconds from its start")
    func graphicWords() throws {
        let cut = try spec(#"""
            {"voiceover":[{"id":"l1","text":"xin chào"},{"id":"l2","text":"ba cây số"}],
             "graphics":[{"id":"g1","media":"card","on":"l2"}]}
            """#)
        let takes = [
            "l1": take("t1", seconds: 2, words: [("xin", 0.1, 0.5), ("chào", 0.5, 1.0)]),
            "l2": take("t2", seconds: 3, words: [("ba", 0.2, 0.6), ("cây", 0.6, 1.0), ("số", 1.0, 1.5)]),
        ]
        let built = try PlanCut.build(cut, clips: [], on: project(), takes: takes)
        let after = built.planner.project
        let heard = PlanEdit.graphicWords(cut, takes: takes, placements: built.placements, fps: after.fps.value)
        let words = heard["g1"]?.array.map { $0.object["text"]?.string ?? "" }
        #expect(words == ["ba", "cây", "số"])
        #expect(heard["g1"]?.array.first?.object["at"] == .number(0.2))

        let plain = PlanEdit.lineFacts(cut, takes: takes, placements: built.placements, on: after, words: false)
        #expect(plain.fields["lines"]?.array.count == 2)
        #expect(plain.fields["graphics"]?.array.first?.object["words"] == nil)
        let worded = PlanEdit.lineFacts(cut, takes: takes, placements: built.placements, on: after, words: true)
        #expect(worded.fields["graphics"]?.array.first?.object["words"] == heard["g1"])
    }

    @Test("With captions, a line whose take has no words warns; a list without lines or graphics adds nothing")
    func linesWithoutWords() throws {
        let cut = try spec(#"{"voiceover":[{"id":"l1","text":"xin chào"}],"captions":{"from":"speech"}}"#)
        let takes = ["l1": take("t1", seconds: 2, words: [])]
        let built = try PlanCut.build(cut, clips: [], on: project(), takes: takes)
        let facts = PlanEdit.lineFacts(cut, takes: takes, placements: built.placements, on: built.planner.project, words: false)
        #expect(facts.problems.contains { $0.id == "no-transcript" && $0.entry == "l1" })

        let clips = try spec(#"{"clips":[{"media":"card","from":0,"to":2}]}"#)
        let none = PlanEdit.lineFacts(clips, takes: [:], placements: [], on: project(), words: true)
        #expect(none.problems.isEmpty && none.fields.isEmpty)
    }
}
