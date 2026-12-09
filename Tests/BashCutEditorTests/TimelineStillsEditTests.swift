import BashCutAutomation
import BashCutEditor
import BashCutEngine
import BashCutProject
import Foundation
import Testing

/// The project-only parts of the timeline stills commands (#695): sheet frames, cells, outputs, keys, compare rows,
/// the review window, levels and text boxes.
struct TimelineStillsEditTests {
    func arguments(_ text: String) throws -> CommandArguments {
        CommandArguments(try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)).object)
    }

    /// Three clips on Main (0–100, 100–200, 200–300), a title 30–90 with plan entry `e1`, and a caption 0–60.
    func project(width: Int = 1080, height: Int = 1920, outputs: [String] = []) -> Project {
        var project = Project(name: "Stills", fps: FrameRate(30, 1))
        var format = project["format"]?.object ?? [:]
        format["width"] = .integer(width)
        format["height"] = .integer(height)
        project["format"] = .object(format)
        project.tracks[0].items = [
            Item(id: "c2", media: "m", at: 100, duration: 100), Item(id: "c1", media: "m", at: 0, duration: 100),
            Item(id: "c3", media: "m", at: 200, duration: 100),
        ]
        var caption = Item(id: "cap", at: 0, duration: 60)
        caption["text"] = .string("Hello")
        project.tracks[2].items = [caption]
        var title = Item(id: "title", at: 30, duration: 60)
        title["text"] = .string("Title")
        title[PlanCut.tag] = .string("e1")
        var titles = Track(id: "t2", kind: TrackKind.text, role: "titles")
        titles.items = [title]
        project.tracks.append(titles)
        if !outputs.isEmpty { project["output"] = .object(["presets": .array(outputs.map(JSONValue.string))]) }
        return project
    }

    @Test("Cuts are the starts of Main clips after the first, in timeline order")
    func cuts() {
        #expect(TimelineStillsEdit.mainCuts(project()) == [100, 200])
        #expect(TimelineStillsEdit.mainCuts(Project(name: "Empty")) == [])
    }

    @Test("A sheet shows listed frames, cuts, titles and entries; every 2 s when nothing is asked; at most the maximum")
    func sheetFrames() throws {
        let edit = project()
        #expect(try TimelineStillsEdit.sheetFrames(edit, arguments(#"{}"#), maximum: 400) == [0, 60, 120, 180, 240])
        #expect(try TimelineStillsEdit.sheetFrames(edit, arguments(#"{"at":"first, last, 5, 900"}"#), maximum: 400) == [0, 5, 299])
        #expect(try TimelineStillsEdit.sheetFrames(edit, arguments(#"{"cuts":true,"text":true}"#), maximum: 400) == [0, 60, 100, 200])
        #expect(try TimelineStillsEdit.sheetFrames(edit, arguments(#"{"entries":"e1","every":5}"#), maximum: 400) == [0, 60, 150])
        #expect(throws: RPCFailure.self) { try TimelineStillsEdit.sheetFrames(edit, arguments(#"{"at":"middle"}"#), maximum: 400) }
        #expect(throws: RPCFailure.self) { try TimelineStillsEdit.sheetFrames(edit, arguments(#"{"every":0.1}"#), maximum: 10) }
        #expect(throws: RPCFailure.self) { try TimelineStillsEdit.entryFrames(edit, "missing") }
    }

    @Test("A cell lists the visual items at its frame and the text on screen")
    func cell() {
        let cell = TimelineStillsEdit.cellIndex(project(), frame: 45, cell: 3)
        #expect(cell["cell"] == .integer(3) && cell["frame"] == .integer(45) && cell["seconds"] == .number(1.5))
        #expect(cell["items"] == .array(["c1", "cap", "title"].map(JSONValue.string)))
        #expect(cell["text"] == .array(["Hello", "Title"].map(JSONValue.string)))
    }

    @Test("Outputs are the named or project presets of the frame's shape, each platform once; an unknown name fails")
    func platforms() throws {
        let vertical = project(outputs: ["tiktok", "youtube1080", "tiktok"])
        #expect(try TimelineStillsEdit.sheetPlatforms(vertical, nil).isEmpty)
        #expect(try TimelineStillsEdit.sheetPlatforms(vertical, "all").map(\.id) == ["tiktok"])
        #expect(try TimelineStillsEdit.sheetPlatforms(vertical, "shorts, reels, quickDraft").map(\.id) == ["shorts", "reels"])
        #expect(try TimelineStillsEdit.sheetPlatforms(project(width: 1920, height: 1080), "youtube1080").map(\.id) == ["youtube"])
        #expect(throws: RPCFailure.self) { try TimelineStillsEdit.sheetPlatforms(vertical, "nonsense") }
    }

    @Test("The sheet key follows the revision and request; the layout follows the frame's shape")
    func keyAndLayout() {
        let edit = project()
        let key = TimelineStillsEdit.sheetKey(edit, frames: [0, 30], size: 320, grid: (nil, nil), platforms: [])
        #expect(key.count == 24)
        #expect(key == TimelineStillsEdit.sheetKey(edit, frames: [0, 30], size: 320, grid: (nil, nil), platforms: []))
        #expect(key != TimelineStillsEdit.sheetKey(edit, frames: [0, 30], size: 320, grid: (4, nil), platforms: []))
        var later = edit
        later.revision += 1
        #expect(key != TimelineStillsEdit.sheetKey(later, frames: [0, 30], size: 320, grid: (nil, nil), platforms: []))
        #expect(TimelineStillsEdit.sheetLayout(edit, columns: nil, rows: nil) == (8, 24))
        #expect(TimelineStillsEdit.sheetLayout(project(width: 1920, height: 1080), columns: nil, rows: nil) == (6, 36))
        #expect(TimelineStillsEdit.sheetLayout(edit, columns: 4, rows: 2) == (4, 8))
    }

    @Test("Compare rows are frames inside the edit, then item middles; 1–40 in all")
    func compareRows() throws {
        let edit = project()
        let rows = try TimelineStillsEdit.compareRows(edit, arguments(#"{"frames":"10, 20","items":"title"}"#))
        #expect(rows.map(\.frame) == [10, 20, 60] && rows.map(\.item) == [nil, nil, "title"])
        #expect(throws: RPCFailure.self) { try TimelineStillsEdit.compareRows(edit, arguments(#"{"frames":"300"}"#)) }
        #expect(throws: RPCFailure.self) { try TimelineStillsEdit.compareRows(edit, arguments(#"{"items":"nope"}"#)) }
        #expect(throws: RPCFailure.self) { try TimelineStillsEdit.compareRows(edit, arguments(#"{}"#)) }
    }

    @Test("The review window stays inside the timeline and steps through its frames")
    func window() throws {
        let edit = project()
        let start = try TimelineStillsEdit.window(edit, center: 2, span: 6, step: 1)
        #expect(start.first == 0 && start.last == 8 && start.frames == Array(0...8))
        let end = try TimelineStillsEdit.window(edit, center: 297, span: 6, step: 2)
        #expect(end.first == 291 && end.last == 299 && end.frames == [291, 293, 295, 297, 299])
        #expect(throws: RPCFailure.self) { try TimelineStillsEdit.window(edit, center: 300, span: 6, step: 1) }
    }

    @Test("The level per frame is the mean power of its 10 ms windows; null without levels")
    func levels() {
        let levels: [Float] = [-20, -20, -20, -10, -10, -10, -10]
        let rows = TimelineStillsEdit.frameLevels([10, 11, 20], first: 10, fps: 30, levels: levels)
        #expect(rows[0] == .object(["frame": .integer(10), "db": .number(-20)]))
        #expect(rows[1] == .object(["frame": .integer(11), "db": .number(-10)]))
        #expect(rows[2] == .object(["frame": .integer(20), "db": .null]))
        #expect(TimelineStillsEdit.frameLevels([0], first: 0, fps: 30, levels: nil) == [.object(["frame": .integer(0), "db": .null])])
    }

    @Test("A box at opacity 0.5 or more is a plate with its fills and colour; a stroke is an outline")
    func plates() {
        var edit = project()
        let index = edit.tracks.count - 1
        edit.tracks[index].items[0]["textStyle"] = .object([
            "fill": .string("#FFFFFF"), "strokeWidth": .integer(2),
            "background": .object(["color": .string("#112233"), "opacity": .number(0.8)]),
        ])
        #expect(TimelineStillsEdit.outlined(edit, "title") && TimelineStillsEdit.plated(edit, "title"))
        let plate = TimelineStillsEdit.plate(edit, "title")
        #expect(plate?.fills == ["#FFFFFF"] && plate?.color == "#112233" && plate?.opacity == 0.8)
        edit.tracks[index].items[0]["textStyle"] = .object(["background": .object(["opacity": .number(0.3)])])
        #expect(!TimelineStillsEdit.plated(edit, "title") && TimelineStillsEdit.plate(edit, "title") == nil)
        #expect(!TimelineStillsEdit.outlined(edit, "title") && !TimelineStillsEdit.outlined(edit, nil))
        #expect(!TimelineStillsEdit.plated(edit, "cap"))
    }
}
