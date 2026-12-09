import Foundation

/// `transcript.cut` (#784): removes heard words (`transcript.words --heard`) from the timeline as one undoable edit.
/// Selected words that follow each other in the heard list with at most `mergeGap` frames between them become one
/// range, so the pause between them goes too; each range grows by `pad` frames on both sides, but never into a word
/// that stays; ranges that then touch are joined. The ranges are cut with `rippleDeleteRange` from the last to the
/// first, so every range is still at the frames it was planned at, in one group (one undo step).
public struct TranscriptCut: Sendable, Equatable {
    public struct Range: Sendable, Equatable {
        /// Timeline frames `[from, to)` to remove.
        public let from: Int
        public let to: Int
        /// The heard words inside it, in timeline order.
        public let words: [TimelineTranscript.HeardWord]
    }

    public let ranges: [Range]

    /// The frames all ranges remove.
    public var frames: Int { ranges.reduce(0) { $0 + $1.to - $1.from } }

    /// Plans the cut of the heard words of `transcripts` (as `heardWords` lists them, limited to `media`) chosen by
    /// `indices` (positions in that list) and `ids` (`<media>:<word>`, every place that word is heard). Throws when
    /// nothing is chosen or an index or ID is not heard.
    public static func plan(
        _ project: Project, transcripts: [String: SourceTranscript], media: String? = nil, indices: [Int] = [],
        ids: [String] = [], pad: Int = 0, mergeGap: Int = 0
    ) throws -> TranscriptCut {
        guard pad >= 0, mergeGap >= 0 else { throw ProjectError.invalid("pad and mergeGap must not be negative") }
        let heard = TimelineTranscript.heardWords(project, transcripts: transcripts, media: media)
        guard !indices.isEmpty || !ids.isEmpty else { throw ProjectError.invalid("Choose words by index or id") }
        var chosen = Set<Int>()
        for index in indices {
            guard heard.indices.contains(index) else {
                throw ProjectError.invalid("No heard word \(index): the timeline has \(heard.count)")
            }
            chosen.insert(index)
        }
        for id in ids {
            let matches = heard.filter { $0.id == id }.map(\.index)
            guard !matches.isEmpty else { throw ProjectError.invalid("Word \(id) is not heard on the timeline") }
            chosen.formUnion(matches)
        }
        let kept = heard.filter { !chosen.contains($0.index) }
        var runs: [(at: Int, end: Int, words: [TimelineTranscript.HeardWord])] = []
        for index in chosen.sorted() {
            let word = heard[index]
            if let last = runs.last, last.words.last?.index == index - 1, word.at - last.end <= mergeGap {
                runs[runs.count - 1] = (min(last.at, word.at), max(last.end, word.end), last.words + [word])
            } else {
                runs.append((word.at, word.end, [word]))
            }
        }
        let duration = project.duration
        var ranges: [Range] = []
        for run in runs {
            let lower = kept.filter { $0.at < run.at }.map { min($0.end, run.at) }.max() ?? 0
            let upper = kept.filter { $0.end > run.end }.map { max($0.at, run.end) }.min() ?? duration
            let from = min(run.at, max(0, lower, run.at - pad))
            let to = max(run.end, min(upper, run.end + pad, duration))
            if let last = ranges.last, from <= last.to {
                ranges[ranges.count - 1] = Range(from: last.from, to: max(last.to, to), words: last.words + run.words)
            } else {
                ranges.append(Range(from: from, to: to, words: run.words))
            }
        }
        return TranscriptCut(ranges: ranges)
    }

    /// The edit: one group of `rippleDeleteRange` ops on every layer (linked sound with its picture, music beds
    /// keeping their source running), last range first.
    public func operation(label: String, author: Author) -> EditOperation {
        .group(label: label, author: author, ops: ranges.reversed().map { range in
            .rippleDeleteRange(from: range.from, to: range.to, tracks: nil, continuous: nil)
        })
    }

    /// `ranges` as JSON at `fps`: from, to, frames, seconds, the words' indices, IDs and text.
    public func json(fps: FrameRate) -> JSONValue {
        .array(ranges.map { range in
            .object([
                "from": .integer(range.from), "to": .integer(range.to), "frames": .integer(range.to - range.from),
                "seconds": .number((Double(range.to - range.from) / fps.value * 1000).rounded() / 1000),
                "words": .array(range.words.map { .integer($0.index) }),
                "ids": .array(range.words.map { .string($0.id) }),
                "text": .string(range.words.map(\.text).joined(separator: " ")),
            ])
        })
    }
}
