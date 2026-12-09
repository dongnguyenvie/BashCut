import BashCutInterchange
import BashCutProject
import Foundation
import Testing

private func fixture() -> Project {
    var project = Project(name: "Handoff & <cut>", fps: FrameRate(30_000, 1_001))
    project.media = [
        Media(fields: [
            "id": .string("m1"), "path": .string("footage/a b.mov"), "kind": .string("video"),
            "fps": FrameRate(24, 1).json, "frames": .integer(480), "width": .integer(1920), "height": .integer(1080),
            "hasAudio": .bool(true),
        ]),
        Media(fields: [
            "id": .string("m2"), "path": .string("music/bed.wav"), "kind": .string("audio"),
            "fps": FrameRate(30, 1).json, "frames": .integer(900),
        ]),
    ]
    var tracks = project.tracks
    var first = Item(id: "c1", media: "m1", at: 0, duration: 60, sourceIn: 24)
    first["linkedAudio"] = .string("c1a")
    var firstSound = Item(id: "c1a", media: "m1", at: 0, duration: 60, sourceIn: 24)
    firstSound["linkedVideo"] = .string("c1")
    var second = Item(id: "c2", media: "m1", at: 60, duration: 60, sourceIn: 120)
    second["speed"] = .number(2)
    var third = Item(id: "c3", media: "m1", at: 150, duration: 30)
    third["linkedAudio"] = .string("c3a")
    var thirdSound = Item(id: "c3a", media: "m1", at: 150, duration: 30)
    thirdSound["linkedVideo"] = .string("c3")
    tracks[3].items = [firstSound, thirdSound]
    tracks[0].items = [first, second, third]
    tracks[1].items = [Item(id: "o1", media: "m1", at: 30, duration: 30)]
    var caption = Item(id: "cap", at: 10, duration: 40)
    caption["text"] = .string("Hello <b> & \"you\"")
    tracks[2].items = [caption]
    tracks[5].items = [Item(id: "bed", media: "m2", at: 0, duration: 180)]
    project.tracks = tracks
    project.markers = [TimelineMarker(id: "s", at: 60, kind: "section", label: "Hook")]
    project.transitions = [TimelineTransition(id: "t", kind: "dissolve", from: "c1", to: "c2", duration: 10)]
    return project
}

private let root = URL(fileURLWithPath: "/Projects/demo")

private func fcpxml(_ exporter: FinalCutProXMLExporter) throws -> String {
    try #require(String(bytes: exporter.data(for: fixture()), encoding: .utf8))
}

/// Apple's FCPXML 1.11 DTD is not redistributed: it is read from an installed Apple app that ships it (iMovie or
/// Final Cut Pro) at test time.
private let installedDTD: URL? = {
    let relative = "Contents/Frameworks/Interchange.framework/Versions/A/Resources/FCPXMLv1_11.dtd"
    let apps = (try? FileManager.default.contentsOfDirectory(atPath: "/Applications")) ?? []
    return apps.filter { $0.hasSuffix(".app") }.sorted()
        .map { URL(fileURLWithPath: "/Applications/\($0)/\(relative)") }
        .first { FileManager.default.fileExists(atPath: $0.path) }
}()

private func validate(_ data: Data, dtd: URL) throws {
    let document = try XMLDocument(data: data, options: [])
    document.dtd = try XMLDTD(contentsOf: dtd, options: [])
    document.dtd?.name = "fcpxml"
    try document.validate()
}

@Test(
    "FCPXML 1.11 export validates against Apple's DTD",
    .enabled(if: installedDTD != nil, "Skipped: FCPXMLv1_11.dtd not found (install iMovie or Final Cut Pro)"))
func fcpxmlValidatesAgainstDTD() throws {
    let dtd = try #require(installedDTD)
    try validate(FinalCutProXMLExporter(mediaRoot: root).data(for: fixture()), dtd: dtd)
    try validate(FinalCutProXMLExporter().data(for: Project(name: "Empty")), dtd: dtd)
}

@Test("FCPXML export golden file")
func fcpxmlGolden() throws {
    let text = try fcpxml(FinalCutProXMLExporter(mediaRoot: root))
    let golden = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("Resources/handoff.fcpxml")
    if ProcessInfo.processInfo.environment["BASHCUT_UPDATE_GOLDEN"] == "1" {
        try text.write(to: golden, atomically: true, encoding: .utf8)
    }
    #expect(text == (try String(contentsOf: golden, encoding: .utf8)))
}

@Test("FCPXML export uses exact rational times, speed, transitions, markers and titles")
func fcpxmlContent() throws {
    let text = try fcpxml(FinalCutProXMLExporter(mediaRoot: root))
    #expect(text.contains("<fcpxml version=\"1.11\">"))
    #expect(text.contains("frameDuration=\"1001/30000s\""))
    // 60 frames at 30000/1001 fps, a clip at 24 fps starting at frame 24.
    #expect(text.contains("duration=\"1001/500s\""))
    #expect(text.contains("start=\"1s\""))
    #expect(text.contains("<timeMap>"))
    #expect(text.contains("<transition name=\"dissolve\" offset=\"11011/6000s\" duration=\"1001/3000s\">"))
    #expect(text.contains("<marker start=\"5s\""))
    #expect(text.contains("<title ref=\"rTitle\" lane=\"2\""))
    #expect(text.contains("Hello &lt;b&gt; &amp; &quot;you&quot;"))
    #expect(text.contains("lane=\"-1\""))
    #expect(text.contains("src=\"file:///Projects/demo/footage/a%20b.mov\""))
}

@Test("FCPXML export keeps relative media paths without a project folder")
func fcpxmlMediaRoot() throws {
    let text = try fcpxml(FinalCutProXMLExporter())
    #expect(text.contains("src=\"music/bed.wav\""))
}
