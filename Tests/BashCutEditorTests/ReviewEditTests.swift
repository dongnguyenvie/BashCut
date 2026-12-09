import BashCutAutomation
import BashCutEditor
import BashCutEngine
import BashCutProject
import Foundation
import Testing

/// The project-only parts of the review commands (#695): outputs, listing, rounds, verify rows, accept and sync.
struct ReviewEditTests {
    func json(_ text: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    func arguments(_ text: String) throws -> CommandArguments {
        CommandArguments(try json(text).object)
    }

    func issue(_ id: String, at frame: Int, to end: Int? = nil, _ severity: ReviewSeverity = .warning) -> ReviewIssue {
        ReviewIssue(id: id, title: id, detail: "", frame: frame, endFrame: end, severity: severity)
    }

    func project(outputs: [String] = [], width: Int = 1080, height: Int = 1920) throws -> Project {
        var project = Project(name: "Review", fps: FrameRate(30, 1))
        var format = project["format"]?.object ?? [:]
        format["width"] = .integer(width)
        format["height"] = .integer(height)
        project["format"] = .object(format)
        project.tracks[0].items = [Item(media: "m", at: 0, duration: 300)]
        if !outputs.isEmpty { project["output"] = .object(["presets": .array(outputs.map(JSONValue.string))]) }
        return project
    }

    @Test("Outputs are the known presets in order; without any the shape picks the export and Quick Draft measures")
    func outputs() throws {
        let set = try project(outputs: ["shorts", "nonsense", "tiktok"])
        #expect(ReviewEdit.outputPresets(set).map(\.argument) == ["shorts", "tiktok"])
        #expect(ReviewEdit.measurePreset(set).argument == "shorts" && ReviewEdit.primaryPreset(set).argument == "shorts")
        #expect(ReviewEdit.targets(set).measureArguments == ["preset": .string("shorts")])
        let wide = try project(width: 1920, height: 1080)
        #expect(ReviewEdit.primaryPreset(wide) == .youtube1080 && ReviewEdit.measurePreset(wide) == .quickDraft)
        #expect(ReviewEdit.primaryPreset(try project()) == .tiktok && ReviewEdit.targets(wide).platforms.isEmpty)
    }

    @Test("A range needs to after from; no bounds is the whole edit")
    func range() throws {
        #expect(try ReviewEdit.range(arguments(#"{}"#)) == nil)
        #expect(try ReviewEdit.range(arguments(#"{"from":10,"to":20}"#)) == 10..<20)
        #expect(try ReviewEdit.range(arguments(#"{"to":5}"#)) == 0..<5)
        #expect(throws: RPCFailure.self) { try ReviewEdit.range(arguments(#"{"from":5,"to":5}"#)) }
    }

    @Test("The list keeps the range and severity and hides accepted issues unless asked; the summary counts them all")
    func listed() throws {
        var accepted = issue("gap-1", at: 40)
        accepted.accepted = "on purpose"
        let all = [issue("a", at: 0, .error), issue("b", at: 50, to: 120, .info), accepted, issue("c", at: 200)]
        let ranged = ReviewEdit.listed(all, try arguments(#"{"minSeverity":"warning"}"#), range: 30..<100)
        #expect(ranged.inRange.map(\.id) == ["b", "gap-1"] && ranged.issues.isEmpty && ranged.hidden == ["gap-1"])
        let shown = ReviewEdit.listed(all, try arguments(#"{"accepted":true}"#), range: nil)
        #expect(shown.issues.map(\.id) == ["a", "b", "gap-1", "c"] && shown.hidden.isEmpty)
    }

    @Test("Rounds keep one per revision and the last 20; sinceRev must name one of them")
    func rounds() throws {
        let project = try project()
        var rounds: [ReviewEdit.Round] = []
        for revision in [1, 2, 2] { rounds = ReviewEdit.adding((revision, [issue("r\(revision)", at: 0)], project), to: rounds) }
        #expect(rounds.map(\.revision) == [1, 2])
        for revision in 3...30 { rounds = ReviewEdit.adding((revision, [], project), to: rounds) }
        #expect(rounds.count == 20 && rounds.first?.revision == 11)
        #expect(try ReviewEdit.previousRound(arguments(#"{"sinceRev":12}"#), rounds: rounds)?.revision == 12)
        #expect(try ReviewEdit.previousRound(arguments(#"{}"#), rounds: rounds) == nil)
        #expect(throws: RPCFailure.self) { try ReviewEdit.previousRound(arguments(#"{"sinceRev":1}"#), rounds: rounds) }
    }

    @Test("Verify finds the issue in an earlier revision's review, measures around it and reports fixed or persisting")
    func verify() throws {
        let project = try project()
        let rounds: [ReviewEdit.Round] = [
            (3, [issue("black-1", at: 60, to: 90, .error), issue("still-2", at: 200), issue("note", at: 0, .info)], project),
            (5, [issue("still-2", at: 210)], project),
        ]
        let before = try ReviewEdit.before("still-2", rounds: rounds, revision: 5)
        #expect(before.revision == 3 && before.issue.frame == 200)
        #expect(try ReviewEdit.before("still-2", rounds: rounds, revision: 3).revision == 5)
        #expect(throws: RPCFailure.self) { try ReviewEdit.before("gone", rounds: rounds, revision: 5) }

        #expect(ReviewEdit.earlier(rounds, revision: 5)?.revision == 3)
        #expect(ReviewEdit.verifyIDs("all", earlier: rounds[0]) == ["black-1", "still-2"])
        #expect(ReviewEdit.verifyIDs(" a, ,b ", earlier: nil) == ["a", "b"])
        #expect(ReviewEdit.verifyRange([rounds[0].issues[0]], project: project) == 30..<120)
        #expect(ReviewEdit.verifyRange([issue("x", at: 290)], project: project) == 260..<300)
        #expect(ReviewEdit.verifyRange([], project: project) == nil)

        let now = [issue("still-2", at: 205), issue("jump-3", at: 215)]
        let result = ReviewEdit.verifyResult("still-2", before: before, now: now, range: 170..<240, revision: 6)
        #expect(result["status"] == .string("persisting") && result["beforeRev"] == .integer(3))
        #expect(result["measured"] == .string("picture re-sampled over frames 170–240"))
        #expect(result["nearby"]?.array.compactMap { $0.object["id"]?.string } == ["jump-3"])
        let loud = ReviewEdit.verifyResult("loudness", before: (issue("loudness", at: 0), 3), now: [], range: 0..<30, revision: 6)
        #expect(loud["status"] == .string("fixed") && loud["measured"]?.string?.hasPrefix("loudness needs") == true)

        let rows = [
            ReviewEdit.verifyRow("black-1", beforeRevision: 3, after: nil),
            ReviewEdit.verifyRow("still-2", beforeRevision: 3, after: now[0]),
        ]
        #expect(rows[0]["status"] == .string("fixed") && rows[1]["after"] != nil)
        let summary = ReviewEdit.verifySummary(rows, now: now, earlier: rounds[0], revision: 6).object
        #expect(summary["fixed"] == .integer(1) && summary["persisting"] == .integer(1))
        #expect(summary["new"]?.array.compactMap { $0.object["id"]?.string } == ["jump-3"])
    }

    @Test("Accept records the reason, revision, author and severity; remove reopens and drops an empty review")
    func accept() throws {
        var project = try project()
        project["review"] = .object(["hookSeconds": .number(3)])
        let kept = try ReviewEdit.accepting(
            arguments(#"{"id":"gap-1","reason":"a pause"}"#), project: project, author: .claude, severity: .error)
        #expect(kept.label == "Accept review issue")
        let record = kept.accepted["gap-1"]?.object
        #expect(record?["reason"] == .string("a pause") && record?["author"] == .string("claude"))
        #expect(record?["severity"] == .string("error") && record?["rev"] == .integer(project.revision))
        #expect(kept.patch.object["hookSeconds"] == .number(3))
        #expect(throws: RPCFailure.self) {
            try ReviewEdit.accepting(arguments(#"{"id":"gap-1"}"#), project: project, author: .user, severity: nil)
        }

        project["review"] = .object(["accepted": .object(["gap-1": .object([:])])])
        let reopened = try ReviewEdit.accepting(
            arguments(#"{"id":"gap-1","remove":true}"#), project: project, author: .user, severity: nil)
        #expect(reopened.patch == .null && reopened.accepted.isEmpty && reopened.label == "Reopen review issue")
        #expect(throws: RPCFailure.self) {
            try ReviewEdit.accepting(arguments(#"{"id":"other","remove":true}"#), project: project, author: .user, severity: nil)
        }
    }

    @Test("Picture issues, fixes the panel applies, disabled checks and compare tolerances")
    func lookups() throws {
        #expect(ReviewEdit.isPicture("black-3") && ReviewEdit.isPicture("text-contrast-t1") && !ReviewEdit.isPicture("gap-1"))
        #expect(ReviewEdit.canApply(ReviewFix(command: "timeline.close-gap")) && !ReviewEdit.canApply(ReviewFix(command: "media.transcribe")))
        #expect(!ReviewEdit.canApply(ReviewFix(hint: "by hand")))
        var project = try project()
        project["review"] = try json(#"{"disabledChecks":["p.one","p.two"],"compare":{"lumaDelta":0.1,"note":"x"}}"#)
        #expect(ReviewEdit.disabledChecks(project) == ["p.one", "p.two"])
        #expect(ReviewEdit.compareTolerances(project) == ["lumaDelta": 0.1])
    }

    @Test("Contrast samples every title and at most eight captions; measured rows become contrasts by item")
    func contrast() throws {
        let titles = (0..<3).map { JSONValue.object(["id": .string("t\($0)"), "trackRole": .string("overlay")]) }
        let captions = (0..<20).map { JSONValue.object(["id": .string("c\($0)"), "trackRole": .string(TrackRole.captions)]) }
        let picked = ReviewEdit.contrastRows(.object(["items": .array(titles + captions)]))
        #expect(picked.compactMap { $0.object["id"]?.string } == ["t0", "t1", "t2", "c0", "c2", "c4", "c6", "c8", "c10", "c12", "c14"])
        #expect(ReviewEdit.contrastRows(.object([:])).isEmpty)
        let measured = ReviewEdit.contrasts([
            try json(#"{"id":"t0","contrast":{"ratio":4.5,"frame":12}}"#), try json(#"{"id":"t1"}"#),
        ])
        #expect(measured == ["t0": ReviewPicture.TextContrast(ratio: 4.5, frame: 12)])
    }

    @Test("Sync times cuts by default; events name the kinds and impacts; an unknown event fails")
    func syncEvents() throws {
        #expect(try ReviewEdit.syncEvents(nil) == ([.cuts], false))
        let asked = try ReviewEdit.syncEvents("text, sfx,impacts")
        #expect(asked.kinds == [.text, .sfx] && asked.impacts)
        #expect(throws: RPCFailure.self) { try ReviewEdit.syncEvents("cuts,beats") }
    }

    @Test("Platforms list every platform with the outputs marked and their loudness targets; an unknown id fails")
    func platforms() throws {
        let project = try project(outputs: ["tiktok"])
        let all = ReviewEdit.platformsJSON(project, facts: false).object
        let rows = all["platforms"]?.array ?? []
        #expect(rows.count == OutputPlatform.all.count)
        #expect(rows.filter { $0.object["output"] == .bool(true) }.count == 1)
        #expect(rows.allSatisfy { $0.object["facts"] == nil })
        #expect(all["targets"]?.object["tiktok"]?.object["integratedLUFS"] != nil && all["layout"] != .null)
        let one = try ReviewEdit.platformJSON("tiktok", project: project).object
        #expect(one["overridden"] == .bool(false) && one["facts"] != nil && one["data"] != nil)
        #expect(throws: RPCFailure.self) { try ReviewEdit.platformJSON("myspace", project: project) }
    }
}
