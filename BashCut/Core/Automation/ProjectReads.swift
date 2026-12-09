import BashCutProject
import Foundation

/// The read commands that are pure functions of a project, its undo history and the project folder (#755, headless
/// H0): `project.get`, `timeline.get`, `timeline.changes`, `schema.get`, `media.list`, `captions.find` and
/// `transcript.words`. The app's handlers and `bashcut --offline` call these same functions, so the two cannot
/// return different results for the same saved project.
public enum ProjectReads {
    /// The methods `bashcut --offline` answers from the saved file.
    public static let offlineMethods: Set<String> = [
        "project.get", "timeline.get", "timeline.changes", "schema.get", "media.list", "captions.find",
        "transcript.words",
    ]

    /// `project.get`: the stored project document.
    public static func project(_ project: Project) -> JSONValue { .object(project.fields) }

    /// `timeline.get`: the summary as JSON, or as text with `format: text`.
    public static func timeline(_ project: Project, _ arguments: CommandArguments) -> JSONValue {
        arguments.optionalString("format") == "text"
            ? .string(TimelineSummary.text(project)) : TimelineSummary.json(project)
    }

    /// `timeline.changes`: recent edits from the undo history.
    public static func changes(_ history: ProjectHistory, _ arguments: CommandArguments) throws -> JSONValue {
        TimelineChanges.json(
            history: history, limit: try arguments.int("limit"), author: arguments.optionalString("author"),
            isAgent: \.isAgent)
    }

    /// `schema.get`: the project JSON Schema.
    public static var schema: JSONValue { ProjectSchema.document }

    /// One `media.list` row without the analysis overviews: the stored media, its proxy state (`none`, `queued`,
    /// `ready`) and, as `description`, the shot description's summary (shots stay out of the list; `media.description`
    /// reads them).
    public static func mediaRow(_ media: Media, proxy: String) -> [String: JSONValue] {
        var fields = media.fields
        fields["proxy"] = .string(proxy)
        if fields["description"] != nil { fields["description"] = media.shotDescription?.summaryJSON ?? .null }
        return fields
    }

    /// `media.list` without `analysis`.
    public static func mediaList(_ project: Project, proxy: (Media) -> String) -> JSONValue {
        .array(project.media.map { .object(mediaRow($0, proxy: proxy($0))) })
    }

    /// The proxy state a saved project shows without an app: `ready` when the proxy file exists, else `none` (only a
    /// running app queues proxies).
    public static func savedProxyState(_ media: Media, root: URL) -> String {
        ProjectCache.proxyFile(for: media.id, projectRoot: root) == nil ? "none" : "ready"
    }

    /// The stored transcripts (clamped to measured silences) of the media the timeline uses, or of `media` alone,
    /// keyed by media ID. Media whose file is missing or that has no transcript are left out.
    public static func storedTranscripts(_ project: Project, root: URL, workspace: URL?, media: String? = nil)
        -> [String: SourceTranscript]
    {
        var transcripts: [String: SourceTranscript] = [:]
        for mediaID in usedMedia(project).sorted() where media == nil || mediaID == media {
            guard let asset = project.media.first(where: { $0.id == mediaID }) else { continue }
            transcripts[mediaID] = storedTranscript(asset, root: root, workspace: workspace)
        }
        return transcripts
    }

    /// The asset's stored transcript; nil when its file is missing or unresolvable or it has no transcript.
    private static func storedTranscript(_ asset: Media, root: URL, workspace: URL?) -> SourceTranscript? {
        do {
            let url = try MediaPathResolver.resolve(asset.path, projectRoot: root, workspaceRoot: workspace)
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            return try SourceTranscript.storedClamped(asset, url: url, root: root, workspace: workspace)?.transcript
        } catch {
            return nil
        }
    }

    /// `transcript.words --heard`: words of the stored transcripts as heard on the timeline, with which used media
    /// are transcribed and which (not images) are not.
    public static func heardWords(
        _ project: Project, transcripts: [String: SourceTranscript], from: Int, to: Int?, media: String?
    ) -> JSONValue {
        guard case .object(var result) = TimelineTranscript.heardWordsJSON(
            project, transcripts: transcripts, from: from, to: to, media: media)
        else { return .null }
        let used = usedMedia(project)
        result["transcribed"] = .array(transcripts.keys.sorted().map(JSONValue.string))
        result["untranscribed"] = .array(used.subtracting(transcripts.keys).filter { id in
            project.media.first { $0.id == id }.map { !$0.isImage } ?? false
        }.sorted().map(JSONValue.string))
        return .object(result)
    }

    /// `transcript.words`: caption words, or with `heard` the words of `transcripts` (from `storedTranscripts`).
    public static func transcriptWords(
        _ project: Project, _ arguments: CommandArguments, transcripts: [String: SourceTranscript]
    ) -> JSONValue {
        let from = arguments.optionalInt("from") ?? 0, to = arguments.optionalInt("to")
        let media = arguments.optionalString("media")
        if arguments.bool("heard") {
            return heardWords(project, transcripts: transcripts, from: from, to: to, media: media)
        }
        return TimelineTranscript.wordsJSON(project, from: from, to: to, media: media)
    }

    /// The words heard through the clips from stored transcripts, else the caption words.
    public static func syncWords(_ project: Project, transcripts: [String: SourceTranscript])
        -> (words: [ReviewSync.WordSpan], source: String)
    {
        let spans = { (value: JSONValue) in
            value.object["words"]?.array.compactMap { word -> ReviewSync.WordSpan? in
                guard let at = word.object["at"]?.int, let end = word.object["end"]?.int else { return nil }
                return ReviewSync.WordSpan(at: at, end: end, text: word.object["text"]?.string ?? "")
            } ?? []
        }
        let heard = spans(heardWords(project, transcripts: transcripts, from: 0, to: nil, media: nil))
        if !heard.isEmpty { return (heard, "transcript") }
        let captions = spans(TimelineTranscript.wordsJSON(project))
        return (captions, captions.isEmpty ? "none" : "captions")
    }

    /// `captions.find`: where `text` is said on the timeline, from the heard words (else the caption words).
    public static func findSpoken(_ text: String, in project: Project, transcripts: [String: SourceTranscript])
        -> JSONValue
    {
        let (spans, source) = syncWords(project, transcripts: transcripts)
        let timed = spans.map { CaptionWords.Timed(text: $0.text, start: Double($0.at), end: Double($0.end)) }
        let wanted = SpeechUnits.tokens(text).count
        let found = QuoteRange.find(text, in: timed).filter { $0.matched == wanted }
        return .object([
            "wordSource": .string(source),
            "matches": .array(found.map { match in
                .object([
                    "at": .integer(spans[match.first].at), "end": .integer(spans[match.last].end),
                    "text": .string(spans[match.first...match.last].map(\.text).joined(separator: " ")),
                ])
            }),
        ])
    }

    private static func usedMedia(_ project: Project) -> Set<String> {
        Set(project.tracks.flatMap(\.items).compactMap(\.mediaID))
    }
}

public extension Author {
    /// Agent-authored edits get the ◆ diff markers and the Undo toast; `timeline.changes --author agent` keeps them.
    var isAgent: Bool { [.claude, .codex, .model, .agent, .plugin].contains(self) }
}
