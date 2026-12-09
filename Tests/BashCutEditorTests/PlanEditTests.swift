import BashCutAutomation
import BashCutEditor
import BashCutProject
import Foundation
import Testing

/// `project.set-data`, `plan.check`, `plan.apply` and `plan check --save`: what they read from the arguments and the
/// project and how they shape their results (#695).
struct PlanEditTests {
    func json(_ text: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    func arguments(_ text: String) throws -> CommandArguments {
        CommandArguments(try json(text).object)
    }

    /// A project with media `m` (20 s at 30 fps) and a stored `plan.cut` of one clip.
    func project() throws -> Project {
        var project = Project(name: "Plan", fps: FrameRate(30, 1))
        project.media = [Media(fields: [
            "id": .string("m"), "path": .string("m.mov"), "kind": .string("video"), "fps": FrameRate(30, 1).json,
            "frames": .integer(600),
        ])]
        project["plan"] = try json(#"{"notes":"keep","cut":{"clips":[{"id":"a","media":"m","from":0,"to":4}]}}"#)
        return project
    }

    func failure(_ body: () throws -> Void) -> RPCFailure? {
        do { try body() } catch let failure as RPCFailure { return failure } catch { return nil }
        return nil
    }

    @Test("set-data stores the value; with merge objects merge key by key and null deletes, other values replace")
    func dataValue() throws {
        let current = try json(#"{"goal":"teach","audience":{"age":30,"place":"VN"}}"#)
        let replaced = try PlanEdit.dataValue("brief", try arguments(#"{"value":{"goal":"sell"}}"#), current: current)
        #expect(replaced == (try json(#"{"goal":"sell"}"#)))
        let merged = try PlanEdit.dataValue(
            "brief", try arguments(#"{"value":{"audience":{"age":null,"lang":"vi"}},"merge":true}"#), current: current)
        #expect(merged == (try json(#"{"goal":"teach","audience":{"place":"VN","lang":"vi"}}"#)))
        let array = try PlanEdit.dataValue("brief", try arguments(#"{"value":[1],"merge":true}"#), current: current)
        #expect(array == .array([.integer(1)]))
        #expect(failure { _ = try PlanEdit.dataValue("brief", CommandArguments([:]), current: nil) }?.message == "Give the brief as JSON")
        #expect(PlanEdit.dataLabel("brief") == "Set brief" && PlanEdit.dataLabel("plan") == "Set edit plan")
        #expect(PlanEdit.dataLabel("style") == "Set style")
    }

    @Test("The list comes from cut, else plan.cut, with patch merged over it")
    func cutValue() throws {
        let project = try project()
        let stored = try PlanEdit.cutValue(CommandArguments([:]), project: project)
        #expect(stored == project["plan"]?.object["cut"])
        #expect(try PlanEdit.cutValue(try arguments(#"{"cut":null}"#), project: project) == stored)
        let given = try PlanEdit.cutValue(try arguments(#"{"cut":{"clips":[{"media":"m"}]}}"#), project: project)
        #expect(given == (try json(#"{"clips":[{"media":"m"}]}"#)))
        let patched = try PlanEdit.cutValue(try arguments(#"{"patch":{"clips":[{"id":"a","to":6}]}}"#), project: project)
        #expect(patched?.object["clips"]?.array.first?.object["to"] == .integer(6))
        #expect(PlanEdit.givesCut(try arguments(#"{"patch":{"clips":[]}}"#)))
        #expect(!PlanEdit.givesCut(try arguments(#"{"cut":null,"patch":null}"#)))
        #expect(try PlanEdit.cutValue(CommandArguments([:]), project: Project(name: "Empty")) == nil)
    }

    @Test("Without a list the spec fails with a remediation; a list decodes with its entries")
    func spec() throws {
        let missing = failure { _ = try PlanEdit.spec(CommandArguments([:]), project: Project(name: "Empty")) }
        #expect(missing?.code == -32602)
        #expect(missing?.data?.object["remediation"]?.object["command"] == .string("project.set-data"))
        let spec = try PlanEdit.spec(CommandArguments([:]), project: try project())
        #expect(spec.clips.map(\.id) == ["a"])
        let bad = failure { _ = try PlanEdit.spec(try arguments(#"{"cut":{"clips":[]}}"#), project: Project(name: "Empty")) }
        #expect(bad?.code == -32602)
    }

    @Test("plan.cut.review merges over the project's limits; a plan without limits gives none")
    func review() throws {
        var project = try project()
        project["review"] = try json(#"{"hookSeconds":3,"minShotSeconds":1}"#)
        let spec = try PlanEdit.spec(try arguments(#"{"cut":{"clips":[{"media":"m"}],"review":{"hookSeconds":2}}}"#), project: project)
        #expect(PlanEdit.review(spec, project: project) == ["hookSeconds": .integer(2), "minShotSeconds": .integer(1)])
        #expect(PlanEdit.review(try PlanEdit.spec(CommandArguments([:]), project: project), project: project) == nil)
        let plan = PlanEdit.plan(project, cut: .object([:]))
        #expect(plan.object["notes"] == .string("keep") && plan.object["cut"] == .object([:]))
    }

    @Test("Save needs baseRev and a given list, and stops on errors no later stage resolves")
    func saveRequest() throws {
        let project = try project()
        let clean = PlanCutCheck(built: nil, problems: [], json: .object([:]))
        let pending = PlanCut.Problem(id: "no-take", severity: "error", entry: "l1", detail: "voice it")
        let blocker = PlanCut.Problem(id: "cannot-build", severity: "error", entry: nil, detail: "broken")
        let given = try arguments(#"{"baseRev":4,"patch":{"clips":[{"id":"a","to":5}]}}"#)

        #expect(failure { _ = try PlanEdit.saveRequest(clean, try arguments(#"{"cut":{}}"#), project: project) }?.message
            == "save needs baseRev (the project revision, or last)")
        #expect(failure { _ = try PlanEdit.saveRequest(clean, try arguments(#"{"baseRev":4}"#), project: project) }?.message
            .hasPrefix("Nothing to save") == true)
        let blocked = failure {
            _ = try PlanEdit.saveRequest(PlanCutCheck(built: nil, problems: [pending, blocker], json: .null), given, project: project)
        }
        #expect(blocked?.data?.object["problems"]?.array.count == 1)
        #expect(blocked?.message.contains("graphic-no-media and no-take") == true)

        let saved = try PlanEdit.saveRequest(PlanCutCheck(built: nil, problems: [pending], json: .null), given, project: project)
        #expect(saved.baseRevision == 4)
        #expect(saved.cut.object["clips"]?.array.first?.object["to"] == .integer(5))
    }

    @Test("A failed apply lists the errors only and points at plan check")
    func applyFailure() {
        let warning = PlanCut.Problem(id: "stroke-units", severity: "warning", entry: "t1", detail: "thin")
        let error = PlanCut.Problem(id: "cannot-build", severity: "error", entry: nil, detail: "broken")
        let failure = PlanEdit.applyFailure(PlanCutCheck(built: nil, problems: [warning, error], json: .null))
        #expect(failure.code == -32602)
        #expect(failure.data?.object["problems"]?.array.count == 1)
        #expect(failure.data?.object["remediation"]?.object["command"] == .string("plan.check"))
    }

    @Test("The brief apply result counts clips, lines and graphics and keeps only the sheet's image paths")
    func briefApply() throws {
        let full = try json(#"""
            {"rev":5,"clips":[{"id":"a"},{"id":"b"}],"changes":[1],"items":[1],"lines":[{"id":"l1"}],"graphics":[],
             "sheet":{"sheets":[{"path":"/s/1.png","cells":[1]},{"path":"/s/2.png"}]},"review":[]}
            """#).object
        let brief = PlanEdit.briefApply(full).object
        #expect(brief["clips"] == .integer(2) && brief["lines"] == .integer(1) && brief["graphics"] == nil)
        #expect(brief["changes"] == nil && brief["items"] == nil && brief["rev"] == .integer(5) && brief["review"] == .array([]))
        #expect(brief["sheet"] == .array([.string("/s/1.png"), .string("/s/2.png")]))
        #expect(PlanEdit.briefApply([:]).object == ["clips": .integer(0)])
    }

    @Test("Apply's review leaves out info rows; built items list the tagged items without their linked audio")
    func applyRows() throws {
        let review = try json(#"{"review":[{"id":"a","severity":"info"},{"id":"b","severity":"warning"}]}"#)
        #expect(PlanEdit.applyReview(PlanCutCheck(built: nil, problems: [], json: review)).array.map { $0.object["id"] }
            == [.string("b")])
        var project = Project(name: "Built")
        var clip = Item(id: "v", media: "m", at: 0, duration: 30)
        clip[PlanCut.tag] = .string("a")
        var audio = Item(id: "au", media: "m", at: 0, duration: 30)
        audio[PlanCut.tag] = .string("a")
        audio["linkedVideo"] = .string("v")
        project.tracks[0].items = [clip, Item(id: "hand", media: "m", at: 30, duration: 30)]
        project.tracks[3].items = [audio]
        #expect(PlanEdit.builtItems(project) == .array([.object(["item": .string("v"), "entry": .string("a")])]))
    }

    @Test("Apply logs story and rough cut, and voiceover and captions when the list has them")
    func appliedStages() throws {
        let project = try project()
        let clips = try PlanEdit.spec(try arguments(#"{"cut":{"clips":[{"media":"m","section":"hook"},{"media":"m"}]}}"#), project: project)
        let stages = PlanEdit.appliedStages(clips, baseRevision: 3, revision: 4)
        #expect(stages.map(\.stage) == ["story", "rough-cut"])
        #expect(stages[0].evidence == ["plan.cut: 2 clips in 1 sections", "plan check ok at rev 3"])
        #expect(stages[1].evidence == ["plan.apply rev 4", "2 clips"])
        let lines = try PlanEdit.spec(
            try arguments(#"{"cut":{"voiceover":[{"text":"Xin chào"}],"captions":{"from":"speech"}}}"#), project: project)
        let voiced = PlanEdit.appliedStages(lines, baseRevision: 3, revision: 4)
        #expect(voiced.map(\.stage) == ["story", "rough-cut", "voiceover", "captions"])
        #expect(voiced[0].evidence.first == "plan.cut: 1 voiceover lines in 0 sections")
        #expect(voiced[3].evidence == ["plan.apply rev 4 captions from plan.cut"])
    }

    @Test("Caption counts say when the cues are the ones the timeline held; sections give start and length in seconds")
    func captionsAndSections() {
        var before = Project(name: "Captions", fps: FrameRate(30, 1))
        var cue = Item(id: "c1", at: 0, duration: 30)
        cue[PlanCut.tag] = .string("captions")
        before.tracks[2].items = [cue]
        #expect(PlanEdit.captionCounts(before: before, after: before) == ["captions": .integer(1), "captionsKept": .bool(true)])
        #expect(PlanEdit.captionCounts(before: Project(name: "Empty"), after: before) == ["captions": .integer(1)])
        #expect(PlanEdit.captionCounts(before: before, after: Project(name: "Empty")) == ["captions": .integer(0)])

        var after = before
        after.tracks[0].items = [Item(media: "m", at: 0, duration: 90)]
        after.markers = [
            TimelineMarker(id: "s2", at: 45, kind: "section", label: "Body"), TimelineMarker(id: "s1", at: 0, kind: "section", label: "Hook"),
            TimelineMarker(id: "n", at: 10, kind: "note", label: "Note"),
        ]
        #expect(PlanEdit.sections(after) == .array([
            .object(["id": .string("s1"), "label": .string("Hook"), "at": .number(0), "seconds": .number(1.5)]),
            .object(["id": .string("s2"), "label": .string("Body"), "at": .number(1.5), "seconds": .number(1.5)]),
        ]))
    }
}
