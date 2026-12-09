import Foundation

public extension TimelineTranscript {
    /// One word of a stored source transcript as heard on the timeline now (`transcript.words --heard`).
    struct HeardWord: Sendable, Equatable {
        /// Position in the heard list (timeline order); only valid for the revision it was read at.
        public let index: Int
        /// `<media>:<word index in that media's transcript>`, the same across edits for as long as the transcript.
        public let id: String
        public let text: String
        /// Timeline frames, `end` exclusive and after `at`.
        public let at: Int
        public let end: Int
        public let mediaID: String
        /// The clip it is heard through.
        public let item: String
        /// Index into the media transcript's `words`.
        public let sourceIndex: Int
        /// The provider's speaker label, when it gave one.
        public var speaker: String?
    }

    /// Words of stored source transcripts as they are heard on the timeline now (P0-A2): every word of a media whose
    /// middle falls inside a clip that plays it (audio clips, the sound of a video clip; muted clips and freeze
    /// frames left out), at timeline frames through that clip's trim and speed, in timeline order. `media` keeps one
    /// media.
    static func heardWords(
        _ project: Project, transcripts: [String: SourceTranscript], media: String? = nil
    ) -> [HeardWord] {
        var all: [HeardWord] = []
        for (mediaID, transcript) in transcripts where media == nil || mediaID == media {
            for (clip, asset) in project.audibleClips(mediaID) where asset.fps.value > 0 {
                let source = project.sourceSpan(of: clip, media: asset)
                let first = transcript.words.partitioningIndex { $0.end > source.lowerBound }
                for (offset, word) in transcript.words[first...].prefix(while: { $0.start < source.upperBound })
                    .enumerated()
                {
                    let middle = (word.start + word.end) / 2
                    guard source.contains(middle) else { continue }
                    let at = max(clip.at, project.frame(atSource: max(word.start, source.lowerBound), in: clip, media: asset))
                    let end = min(clip.end, project.frame(atSource: min(word.end, source.upperBound), in: clip, media: asset))
                    let sourceIndex = first + offset
                    all.append(HeardWord(
                        index: 0, id: "\(mediaID):\(sourceIndex)", text: word.text, at: at, end: max(end, at + 1),
                        mediaID: mediaID, item: clip.id, sourceIndex: sourceIndex, speaker: word.speaker))
                }
            }
        }
        all.sort { ($0.at, $0.end, $0.id) < ($1.at, $1.end, $1.id) }
        return all.enumerated().map { index, word in
            HeardWord(
                index: index, id: word.id, text: word.text, at: word.at, end: word.end, mediaID: word.mediaID,
                item: word.item, sourceIndex: word.sourceIndex, speaker: word.speaker)
        }
    }

    /// `heardWords` as JSON rows: the word's timing fields, the provider's confidence, speaker, event and no-speech
    /// probability, `item` (the clip), `id` and `index`. `from`/`to` keep the words that overlap that frame span.
    static func heardWordsJSON(
        _ project: Project, transcripts: [String: SourceTranscript], from: Int = 0, to: Int? = nil,
        media: String? = nil
    ) -> JSONValue {
        let fps = project.fps.value
        let all = heardWords(project, transcripts: transcripts, media: media)
        var previousEnd: Int?
        var rows: [JSONValue] = []
        for entry in all {
            defer { previousEnd = max(previousEnd ?? entry.end, entry.end) }
            guard entry.end > from, to.map({ entry.at < $0 }) ?? true,
                  let word = transcripts[entry.mediaID]?.words[entry.sourceIndex]
            else { continue }
            let heard = Word(
                text: entry.text, at: entry.at, end: entry.end, mediaID: entry.mediaID,
                source: (entry.item, word.start, word.end))
            var row = heard.json(fps: fps).object
            for (key, value) in SourceTranscript.json(word) where !["text", "start", "end"].contains(key) {
                row[key] = value
            }
            row["item"] = .string(entry.item)
            row["timing"] = .string("source")
            row["id"] = .string(entry.id)
            row["index"] = .integer(entry.index)
            if let previousEnd { row["gapBefore"] = .integer(entry.at - previousEnd) }
            rows.append(.object(row))
        }
        return .object([
            "revision": .integer(project.revision), "fps": .number(fps), "heard": .bool(true),
            "count": .integer(rows.count), "total": .integer(all.count), "words": .array(rows),
        ])
    }
}
