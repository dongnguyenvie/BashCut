import Testing

@testable import BashCutProject

/// `clip.reframe --subject-by-speaker` (#785): two people in every picture, generated boxes and speaker spans; the
/// framing cuts to whoever speaks, holding each framing at least `minHold`.
struct SubjectReframeSpeakerTests {
    /// A 1920×1080, 30 fps source on a 1080×1920 canvas; the item plays source seconds 1…9 on frames 0…240, and every
    /// picture (one per source second) has a face left (centre 0.25) and right (centre 0.75).
    func setup() -> (Project, Media, Item, MediaSubjects) {
        var project = Project(name: "Podcast", fps: FrameRate(30, 1))
        project["format"] = .object(["width": .integer(1080), "height": .integer(1920), "fps": FrameRate(30, 1).json])
        let media = Media(fields: [
            "id": .string("m"), "path": .string("m.mov"), "kind": .string("video"), "fps": FrameRate(30, 1).json,
            "frames": .integer(300), "width": .integer(1920), "height": .integer(1080),
        ])
        let subjects = MediaSubjects(samples: (0..<10).map { second in
            MediaSubjects.Sample(seconds: Double(second), faces: [
                MediaSubjects.Box(x: 0.7, y: 0.3, width: 0.1, height: 0.2, confidence: 0.9),
                MediaSubjects.Box(x: 0.2, y: 0.3, width: 0.1, height: 0.2, confidence: 0.9),
            ])
        }, step: 1)
        return (project, media, Item(id: "a", media: "m", at: 0, duration: 240, sourceIn: 30), subjects)
    }

    /// A from 0, a 5-frame B interjection at 60, A again from 65, B from 150 to the end.
    let spans = [
        SubjectReframe.SpeakerSpan(speaker: "A", at: 0, end: 60), .init(speaker: "B", at: 60, end: 65),
        .init(speaker: "A", at: 65, end: 150), .init(speaker: "B", at: 150, end: 240),
    ]

    func plan(minHold: Double, spans: [SubjectReframe.SpeakerSpan]? = nil) throws -> SubjectReframe.Plan {
        let (project, media, item, subjects) = setup()
        var options = SubjectReframe.Options()
        options.minHoldSeconds = minHold
        let cut = SubjectReframe.SpeakerCut(spans: spans ?? self.spans, subjects: ["A": .left, "B": .right])
        return try SubjectReframe.plan(item, media: media, project: project, subjects: subjects, options: options, speakers: cut)
    }

    @Test("Cuts at speaker changes; a turn shorter than minHold gets no cut")
    func minHoldRespected() throws {
        let plan = try plan(minHold: 1)
        #expect(plan.applied == "reframe")
        #expect(plan.segments.map(\.frame) == [0, 150])
        #expect(plan.segments.map(\.speaker) == ["A", "B"])
        // Left face centre 0.25 → pan right of centre, right face 0.75 → left; each clamped inside the picture.
        #expect(plan.segments[0].pan > 0 && plan.segments[1].pan < 0)
        let pan = try #require(plan.patch["keyframes"]?.object["pan"]?.array)
        #expect(pan.map { $0.object["frame"] } == [.integer(0), .integer(150)])
        #expect(pan.allSatisfy { $0.object["ease"] == .string("hold") })
        #expect((plan.coverage.mean ?? 0) > 0.999)
    }

    @Test("Without minHold every speaker change cuts")
    func everyChange() throws {
        let plan = try plan(minHold: 0)
        #expect(plan.segments.map(\.frame) == [0, 60, 65, 150])
        #expect(plan.segments.map(\.speaker) == ["A", "B", "A", "B"])
    }

    @Test("A cut waits until the framing before it held minHold")
    func lateCut() throws {
        // B answers at 20: the cut waits until frame 30; A again at 150.
        let spans: [SubjectReframe.SpeakerSpan] = [
            .init(speaker: "A", at: 0, end: 20), .init(speaker: "B", at: 20, end: 150), .init(speaker: "A", at: 150, end: 240),
        ]
        let plan = try plan(minHold: 1, spans: spans)
        #expect(plan.segments.map(\.frame) == [0, 30, 150])
        #expect(plan.segments.map(\.speaker) == ["A", "B", "A"])
    }

    @Test("Turns from heard words with speaker labels; unmapped speakers and unlabeled words are skipped")
    func spansFromWords() throws {
        func word(_ index: Int, _ at: Int, _ end: Int, _ speaker: String?) -> TimelineTranscript.HeardWord {
            .init(index: index, id: "m:\(index)", text: "w", at: at, end: end, mediaID: "m", item: "a",
                  sourceIndex: index, speaker: speaker)
        }
        let words = [
            word(0, 0, 10, "A"), word(1, 12, 30, "A"), word(2, 31, 35, nil), word(3, 60, 90, "B"),
            word(4, 95, 100, "C"), word(5, 150, 200, "A"),
        ]
        let spans = SubjectReframe.speakerSpans(words)
        #expect(spans.map(\.speaker) == ["A", "B", "C", "A"])
        #expect(spans[0] == .init(speaker: "A", at: 0, end: 30))
        let plan = try plan(minHold: 1, spans: spans)
        #expect(plan.segments.map(\.frame) == [0, 60, 150])
        #expect(plan.segments.map(\.speaker) == ["A", "B", "A"])
    }

    @Test("No mapped speaker in the clip is an error; the mapping and spans parse")
    func parsing() throws {
        #expect(throws: ProjectError.self) { try plan(minHold: 1, spans: [.init(speaker: "A", at: 300, end: 400)]) }
        #expect(try SubjectReframe.parseSubjects("A=left, B=right,C=2,D=0.6")
            == ["A": .left, "B": .right, "C": .position(2), "D": .share(0.6)])
        #expect(throws: ProjectError.self) { try SubjectReframe.parseSubjects("A=middle") }
        #expect(try SubjectReframe.parseSpans("A:0-45, B:45-90") == [
            .init(speaker: "A", at: 0, end: 45), .init(speaker: "B", at: 45, end: 90),
        ])
        #expect(throws: ProjectError.self) { try SubjectReframe.parseSpans("A:45-10") }
    }
}
