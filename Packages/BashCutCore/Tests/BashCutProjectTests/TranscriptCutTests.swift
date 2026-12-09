import Foundation
import Testing

@testable import BashCutProject

/// `transcript.cut` (#784): heard words removed as one undoable edit, through trim and speed.
struct TranscriptCutTests {
    /// 30 fps. Video v (with linked sound a) plays source 1…7 s of m at 2× on frames 0…90. Heard words, as timeline
    /// frames: 0 one 0…6, 1 um 15…21, 2 uh 24…30, 3 two 36…45, 4 three 75…84; "skip" lies before the trim.
    func project() -> Project {
        var video = Item(id: "v", media: "m", at: 0, duration: 90, sourceIn: 30)
        video["speed"] = .number(2)
        video["linkedAudio"] = .string("a")
        var audio = Item(id: "a", media: "m", at: 0, duration: 90, sourceIn: 30)
        audio["speed"] = .number(2)
        audio["linkedVideo"] = .string("v")
        var project = Project(name: "Cut", fps: FrameRate(30, 1))
        project.media = [
            Media(fields: [
                "id": .string("m"), "kind": .string("video"), "path": .string("m.mov"), "fps": .array([.integer(30), .integer(1)]),
                "frames": .integer(300),
            ])
        ]
        project.tracks[project.tracks.firstIndex { $0.id == "v1" }!].items = [video]
        project.tracks[project.tracks.firstIndex { $0.id == "a1" }!].items = [audio]
        return project
    }

    let transcripts: [String: SourceTranscript] = [
        "m": SourceTranscript(
            key: "k", language: "en", provider: [:], transcribedAt: "2026-12-09T00:00:00Z", phrases: [],
            words: [
                .init(text: "skip", start: 0.2, end: 0.5), .init(text: "one", start: 1.0, end: 1.4),
                .init(text: "um", start: 2.0, end: 2.4), .init(text: "uh", start: 2.6, end: 3.0),
                .init(text: "two", start: 3.4, end: 4.0), .init(text: "three", start: 6.0, end: 6.6),
            ])
    ]

    func ranges(_ cut: TranscriptCut) -> [[Int]] { cut.ranges.map { [$0.from, $0.to] } }

    @Test("Heard words map through the clip's trim and speed and carry stable ids")
    func mapping() {
        let words = TimelineTranscript.heardWords(project(), transcripts: transcripts)
        #expect(words.map(\.text) == ["one", "um", "uh", "two", "three"])
        #expect(words.map(\.at) == [0, 15, 24, 36, 75])
        #expect(words.map(\.end) == [6, 21, 30, 45, 84])
        #expect(words.map(\.id) == ["m:1", "m:2", "m:3", "m:4", "m:5"])
        #expect(words.allSatisfy { $0.item == "a" })
        let rows = TimelineTranscript.heardWordsJSON(project(), transcripts: transcripts).object["words"]?.array
        #expect(rows?.map { $0.object["id"] } == words.map { .string($0.id) })
    }

    @Test("Neighboring words merge when the pause between them is short; a kept word between keeps ranges apart")
    func merging() throws {
        let merged = try TranscriptCut.plan(project(), transcripts: transcripts, indices: [1, 2], mergeGap: 15)
        #expect(ranges(merged) == [[15, 30]])
        #expect(merged.ranges[0].words.map(\.text) == ["um", "uh"])
        let apart = try TranscriptCut.plan(project(), transcripts: transcripts, indices: [1, 2], mergeGap: 2)
        #expect(ranges(apart) == [[15, 21], [24, 30]])
        let kept = try TranscriptCut.plan(project(), transcripts: transcripts, indices: [1, 3], mergeGap: 100)
        #expect(ranges(kept) == [[15, 21], [36, 45]])
        let byID = try TranscriptCut.plan(project(), transcripts: transcripts, ids: ["m:2", "m:3"], mergeGap: 15)
        #expect(byID == merged)
    }

    @Test("Padding grows each range but stops at kept words; padded ranges that touch are joined")
    func padding() throws {
        let padded = try TranscriptCut.plan(project(), transcripts: transcripts, indices: [1, 2], pad: 4, mergeGap: 15)
        #expect(ranges(padded) == [[11, 34]])
        let wide = try TranscriptCut.plan(project(), transcripts: transcripts, indices: [1, 2], pad: 10, mergeGap: 15)
        #expect(ranges(wide) == [[6, 36]])
        let joined = try TranscriptCut.plan(project(), transcripts: transcripts, indices: [1, 2], pad: 2, mergeGap: 0)
        #expect(ranges(joined) == [[13, 32]])
        let last = try TranscriptCut.plan(project(), transcripts: transcripts, indices: [4], pad: 10)
        #expect(ranges(last) == [[65, 90]])
    }

    @Test("The cut is one group, last range first, cutting picture and linked sound alike")
    func applying() throws {
        let project = project()
        let cut = try TranscriptCut.plan(project, transcripts: transcripts, indices: [0, 2, 4], mergeGap: 0)
        #expect(ranges(cut) == [[0, 6], [24, 30], [75, 84]])
        let operation = cut.operation(label: "Cut words", author: .claude)
        guard case .group(_, _, let ops) = operation else { Issue.record("Not a group"); return }
        #expect(ops == [
            .rippleDeleteRange(from: 75, to: 84, tracks: nil, continuous: nil),
            .rippleDeleteRange(from: 24, to: 30, tracks: nil, continuous: nil),
            .rippleDeleteRange(from: 0, to: 6, tracks: nil, continuous: nil),
        ])
        let next = try project.applying(operation).project
        #expect(next.duration == 90 - cut.frames)
        for layer in ["v1", "a1"] {
            #expect(next.tracks.first { $0.id == layer }?.items.reduce(0) { $0 + $1.duration } == 69)
        }
        let after = TimelineTranscript.heardWords(next, transcripts: transcripts)
        #expect(after.map(\.text) == ["um", "two"])
    }

    @Test("Unknown indices, unheard ids and an empty choice are refused")
    func refusals() {
        #expect(throws: ProjectError.self) { try TranscriptCut.plan(project(), transcripts: transcripts, indices: [5]) }
        #expect(throws: ProjectError.self) { try TranscriptCut.plan(project(), transcripts: transcripts, ids: ["m:0"]) }
        #expect(throws: ProjectError.self) { try TranscriptCut.plan(project(), transcripts: transcripts) }
    }
}
