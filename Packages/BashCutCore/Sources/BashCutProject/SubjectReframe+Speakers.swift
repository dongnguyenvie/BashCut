import Foundation

/// `clip.reframe --subject-by-speaker` (#785): for a two-person podcast short, the framing cuts to whoever speaks.
/// Speaker turns come from transcript words' `speaker` labels (heard on the timeline, as `transcript.cut` maps them)
/// or are passed in; which box in the picture is which speaker is the agent's mapping. A cut lands at a speaker
/// change unless the framing before it would be shorter than `minHold`, or the turn after it shorter than `minHold`.
public extension SubjectReframe {
    /// One speaker's turn, in timeline frames (`end` exclusive).
    struct SpeakerSpan: Sendable, Equatable {
        public let speaker: String
        public let at: Int
        public let end: Int

        public init(speaker: String, at: Int, end: Int) {
            self.speaker = speaker
            self.at = at
            self.end = end
        }
    }

    /// Which box in the picture is a speaker: among the confident boxes ordered left to right, the leftmost, the
    /// rightmost, the nth (1 based) or the one whose centre is nearest an x share of the picture.
    enum SubjectPick: Sendable, Equatable {
        case left, right
        case position(Int)
        case share(Double)

        /// `left`, `right`, `2` (the second from the left) or `0.7` (nearest that x share).
        public init?(_ text: String) {
            let value = text.trimmingCharacters(in: .whitespaces).lowercased()
            switch value {
            case "left": self = .left
            case "right": self = .right
            default:
                if let position = Int(value), position >= 1 {
                    self = .position(position)
                } else if value.contains("."), let share = Double(value), (0...1).contains(share) {
                    self = .share(share)
                } else {
                    return nil
                }
            }
        }

        func box(in pool: [MediaSubjects.Box]) -> MediaSubjects.Box? {
            let ordered = pool.sorted { $0.centerX < $1.centerX }
            switch self {
            case .left: return ordered.first
            case .right: return ordered.last
            case .position(let position): return position <= ordered.count ? ordered[position - 1] : nil
            case .share(let share): return ordered.min { abs($0.centerX - share) < abs($1.centerX - share) }
            }
        }
    }

    /// Speaker turns and who each speaker is in the picture.
    struct SpeakerCut: Sendable, Equatable {
        public var spans: [SpeakerSpan]
        public var subjects: [String: SubjectPick]

        public init(spans: [SpeakerSpan], subjects: [String: SubjectPick]) {
            self.spans = spans
            self.subjects = subjects
        }
    }

    /// Turns from heard words with a speaker label: consecutive words of one speaker make a turn, from its first word
    /// to its last; words without a label are skipped.
    static func speakerSpans(_ words: [TimelineTranscript.HeardWord]) -> [SpeakerSpan] {
        var spans: [SpeakerSpan] = []
        for word in words {
            guard let speaker = word.speaker?.trimmingCharacters(in: .whitespaces), !speaker.isEmpty else { continue }
            if let last = spans.last, last.speaker == speaker {
                spans[spans.count - 1] = SpeakerSpan(speaker: speaker, at: last.at, end: max(last.end, word.end))
            } else {
                spans.append(SpeakerSpan(speaker: speaker, at: word.at, end: word.end))
            }
        }
        return spans
    }

    /// `A:0-45,B:45-90` (timeline frames, end exclusive) as spans.
    static func parseSpans(_ text: String) throws -> [SpeakerSpan] {
        try text.split(separator: ",").map { part in
            let pieces = part.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            let bounds = pieces.count == 2 ? pieces[1].split(separator: "-").compactMap { Int($0) } : []
            guard pieces.count == 2, !pieces[0].isEmpty, bounds.count == 2, bounds[0] >= 0, bounds[1] > bounds[0] else {
                throw ProjectError.invalid("spans: \(part) is not speaker:from-to in timeline frames, to after from")
            }
            return SpeakerSpan(speaker: pieces[0], at: bounds[0], end: bounds[1])
        }
    }

    /// `A=left,B=right` (or a 1-based position from the left, or an x share such as 0.7) as picks.
    static func parseSubjects(_ text: String) throws -> [String: SubjectPick] {
        var picks: [String: SubjectPick] = [:]
        for part in text.split(separator: ",") {
            let pieces = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard pieces.count == 2, !pieces[0].isEmpty, let pick = SubjectPick(pieces[1]) else {
                throw ProjectError.invalid(
                    "speakers: \(part) is not speaker=left, right, a position from the left (1, 2…) or an x share (0.7)")
            }
            picks[pieces[0]] = pick
        }
        guard !picks.isEmpty else { throw ProjectError.invalid("speakers: map at least one speaker, as A=left,B=right") }
        return picks
    }

    /// The framed speaker from each item frame: the first mapped turn from the item's start, then a cut at each change
    /// to another mapped speaker, no sooner than `hold` frames after the last cut and only when the new speaker then
    /// keeps the framing `hold` frames (until the next mapped turn starts). Turns of unmapped speakers are skipped.
    static func speakerCuts(_ cut: SpeakerCut, item: Item, hold: Int) -> [(frame: Int, speaker: String)] {
        let turns = cut.spans.filter { cut.subjects[$0.speaker] != nil }
            .map { SpeakerSpan(speaker: $0.speaker, at: $0.at - item.at, end: $0.end - item.at) }
            .filter { $0.end > 0 && $0.at < item.duration }
            .sorted { ($0.at, $0.end) < ($1.at, $1.end) }
        guard let first = turns.first else { return [] }
        var cuts = [(frame: 0, speaker: first.speaker)]
        for (index, turn) in turns.enumerated().dropFirst() where turn.speaker != cuts[cuts.count - 1].speaker {
            let until = index + 1 < turns.count ? max(turns[index + 1].at, turn.at) : item.duration
            let frame = max(turn.at, cuts[cuts.count - 1].frame + hold)
            guard frame < item.duration, until - frame >= max(1, hold) else { continue }
            cuts.append((frame, turn.speaker))
        }
        return cuts
    }

    /// The picked box of `speaker` in a sampled picture.
    internal static func speakerBox(
        _ sample: MediaSubjects.Sample, pick: SubjectPick, options: Options
    ) -> MediaSubjects.Box? {
        let pool = (options.subject == .person ? sample.people : sample.faces)
            .filter { $0.confidence >= options.minConfidence && $0.area > 0 }
        return pick.box(in: pool)
    }

    /// The speaker framings and, per sampled picture, the box that was framed. A cut whose speaker has no box
    /// anywhere in the clip is dropped (the framing before holds on); the first framing starts at frame 0.
    internal static func speakerFramings( // swiftlint:disable:this function_parameter_count
        _ cut: SpeakerCut, rows: [(frame: Int, sample: MediaSubjects.Sample)], item: Item, fill: PicturePlacement,
        options: Options, fps: Double
    ) throws -> (framings: Framings, found: [(frame: Int, box: MediaSubjects.Box)]) {
        let cuts = speakerCuts(cut, item: item, hold: Int((options.minHoldSeconds * fps).rounded()))
        guard !cuts.isEmpty else {
            throw ProjectError.invalid("No mapped speaker is heard during the clip (speakers: "
                + cut.subjects.keys.sorted().joined(separator: ", ") + ")")
        }
        func boxes(_ speaker: String, from: Int, to: Int) -> [MediaSubjects.Box] {
            guard let pick = cut.subjects[speaker] else { return [] }
            return rows.filter { $0.frame >= from && $0.frame < to }
                .compactMap { speakerBox($0.sample, pick: pick, options: options) }
        }
        var segments: [Segment] = []
        for (index, cutAt) in cuts.enumerated() where segments.last?.speaker != cutAt.speaker {
            let until = index + 1 < cuts.count ? cuts[index + 1].frame : item.duration
            // A turn too short to hold a sampled picture is framed where the speaker sits over the whole clip.
            var seen = boxes(cutAt.speaker, from: cutAt.frame, to: until)
            if seen.isEmpty { seen = boxes(cutAt.speaker, from: 0, to: item.duration) }
            guard !seen.isEmpty else { continue }
            let framing = framing(
                center: (median(seen.map(\.centerX)), median(seen.map(\.centerY))), placement: fill, options: options)
            segments.append(Segment(
                frame: segments.isEmpty ? 0 : cutAt.frame, pan: framing.pan, tilt: framing.tilt, speaker: cutAt.speaker))
        }
        // Each picture is measured against the speaker framed when it shows.
        let found = rows.compactMap { row -> (frame: Int, box: MediaSubjects.Box)? in
            guard let speaker = (segments.last { $0.frame <= row.frame } ?? segments.first)?.speaker,
                let pick = cut.subjects[speaker], let box = speakerBox(row.sample, pick: pick, options: options)
            else { return nil }
            return (row.frame, box)
        }
        return (Framings(segments, moving: false), found)
    }
}
