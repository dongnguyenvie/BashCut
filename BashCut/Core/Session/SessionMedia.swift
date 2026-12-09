import BashCutAutomation
import BashCutEngine
import BashCutProject
import BashCutServices
import Foundation

/// Whether a media has a preview proxy on disk or one being made (`media.list`).
public enum ProxyState: String, Sendable {
    case none, queued, ready
}

/// The open project's media files and what is stored about them (analysis records, transcripts), as the read
/// handlers of both hosts see them.
extension ProjectSession {
    /// The workspace folder media paths may be relative to.
    public var workspace: URL? { host?.sessionSettings.workspace }

    /// Capability jobs that `context.get` lists as analysis in progress.
    public static let analysisJobMethods: Set<String> = ["media.analyze", "media.transcribe", "review.measure"]

    /// The project folder and the original file of `mediaID`.
    public func analysisSource(_ mediaID: String) throws -> (root: URL, media: Media, url: URL) {
        guard let root = projectRoot else { throw RPCFailure(-32602, "Open a saved project first") }
        guard let media = project.media.first(where: { $0.id == mediaID }) else {
            throw RPCFailure(-32602, "Unknown media \(mediaID)")
        }
        guard let url = Self.sourceURL(media, root: root, workspace: workspace) else {
            throw RPCFailure(-32602, "The file of media \(mediaID) is missing")
        }
        return (root, media, url)
    }

    /// The file of `media` when it is there.
    public nonisolated static func sourceURL(_ media: Media, root: URL, workspace: URL?) -> URL? {
        guard let url = try? MediaPathResolver.resolve(media.path, projectRoot: root, workspaceRoot: workspace),
            FileManager.default.fileExists(atPath: url.path)
        else { return nil }
        return url
    }

    /// The stored record of `mediaID` for its file as it is now, or nil when it was not measured (or changed since).
    public func storedAnalysis(_ mediaID: String) throws -> (root: URL, record: MediaAnalysis?) {
        let source = try analysisSource(mediaID)
        let key = try MediaAnalyzer.key(for: source.url)
        return (source.root, MediaAnalyzer.load(key: key, projectRoot: source.root))
    }

    /// The stored transcript of `mediaID` for its file as it is now, or nil, with its words kept out of the silences
    /// `media.analyze` measured (B4), so plan edges, captions and the timeline's words use one set of word times.
    public func storedTranscript(_ mediaID: String) async throws -> SourceTranscript? {
        try await clampedTranscript(mediaID)?.transcript
    }

    /// The stored transcript with its words kept out of measured silences, and how many words moved.
    public func clampedTranscript(_ mediaID: String) async throws -> (transcript: SourceTranscript, moved: Int)? {
        let source = try analysisSource(mediaID)
        return try await Self.clampedTranscript(source.media, url: source.url, root: source.root, workspace: workspace)
    }

    /// The stored transcript with the word times as the recognizer gave them.
    public func rawTranscript(_ mediaID: String) async throws -> SourceTranscript? {
        let source = try analysisSource(mediaID)
        return try await Self.rawTranscript(source.media, url: source.url, root: source.root, workspace: workspace)
    }

    /// The stored transcript of `media` (its file at `url`), read off the main actor.
    @concurrent public nonisolated static func rawTranscript(_ media: Media, url: URL, root: URL, workspace: URL?)
        async throws -> SourceTranscript?
    {
        try SourceTranscript.stored(media, url: url, root: root, workspace: workspace)
    }

    /// `clampedTranscript` read off the main actor; the same function `bashcut --offline` reads (`ProjectReads`).
    @concurrent public nonisolated static func clampedTranscript(_ media: Media, url: URL, root: URL, workspace: URL?)
        async throws -> (transcript: SourceTranscript, moved: Int)?
    {
        try SourceTranscript.storedClamped(media, url: url, root: root, workspace: workspace)
    }

    /// The stored transcripts of the media the timeline uses (or of `media`), read off the main actor.
    public func heardTranscripts(media: String?) async -> [String: SourceTranscript] {
        guard let root = projectRoot else { return [:] }
        return await Self.storedTranscripts(project, root: root, workspace: workspace, media: media)
    }

    @concurrent nonisolated private static func storedTranscripts(
        _ project: Project, root: URL, workspace: URL?, media: String?
    ) async -> [String: SourceTranscript] {
        ProjectReads.storedTranscripts(project, root: root, workspace: workspace, media: media)
    }

    /// `media.list --analysis`: the transcript overview of a media, or transcribed false.
    public func mediaTranscriptOverview(_ media: Media) async -> JSONValue {
        guard !media.isImage, let stored = try? await storedTranscript(media.id) else {
            return .object(["transcribed": .bool(false)])
        }
        return stored.overviewJSON
    }

    /// `media.list --analysis`: the analysis overview of a media, or measured false.
    public func mediaAnalysisOverview(_ media: Media) -> JSONValue {
        guard !media.isImage, let stored = try? storedAnalysis(media.id), let record = stored.record else {
            return .object(["measured": .bool(false)])
        }
        return record.overviewJSON
    }

    /// How much of a media its shot description covers, against the measured shots.
    public func mediaDescriptionCoverage(_ media: Media) -> JSONValue {
        guard let description = media.shotDescription else { return .object(["described": .bool(false)]) }
        let measured = media.isImage ? nil : (try? storedAnalysis(media.id))?.record?.shotSpans()
        var coverage = description.coverage(duration: media.durationSeconds, measured: measured).object
        coverage["described"] = .bool(true)
        for (key, value) in description.summaryJSON.object where key != "shots" { coverage[key] = value }
        return .object(coverage)
    }

    /// Whether `media` has a preview proxy on disk or one being made.
    public func proxyState(_ media: Media) -> ProxyState {
        guard let root = projectRoot else { return .none }
        if ProxyMediaSource.proxyURL(for: media, root: root) != nil { return .ready }
        let label = URL(fileURLWithPath: media.path).lastPathComponent
        return proxies.active.contains { $0.detail == label } ? .queued : .none
    }

    /// For `context.get`: running analysis jobs and the media without a record, transcript or description.
    public func analysisReadiness() async -> JSONValue {
        let stored = await Self.unanalyzed(project.media, root: projectRoot, workspace: workspace)
        let undescribed = project.media.filter { $0.kind != "audio" && $0.fields["description"] == nil }
            .map { JSONValue.string($0.id) }
        let running = jobs.jobs.filter { $0.isActive && Self.analysisJobMethods.contains($0.method) }.map { job in
            JSONValue.object([
                "id": .string(job.id), "method": .string(job.method), "state": .string(job.state.rawValue),
                "progress": job.progress.map(JSONValue.number) ?? .null,
            ])
        }
        return .object([
            "jobs": .array(running), "media": .integer(project.media.count),
            "unmeasured": .array(stored.unmeasured.map(JSONValue.string)),
            "untranscribed": .array(stored.untranscribed.map(JSONValue.string)), "undescribed": .array(undescribed),
        ])
    }

    /// The media without an analysis record, and the sounding ones without a transcript. The file reads (content keys,
    /// cache records) run off the main actor in one hop: done per media with a hop back each, `context.get` took
    /// 150 ms while an export kept the main thread busy (#350).
    nonisolated private static func unanalyzed(_ media: [Media], root: URL?, workspace: URL?) async
        -> (unmeasured: [String], untranscribed: [String])
    {
        var unmeasured: [String] = [], untranscribed: [String] = []
        for media in media where !media.isImage {
            let url = root.flatMap { sourceURL(media, root: $0, workspace: workspace) }
            guard let root, let url else {
                unmeasured.append(media.id)
                if media.hasAudio != false { untranscribed.append(media.id) }
                continue
            }
            if (try? MediaAnalyzer.key(for: url)).flatMap({ MediaAnalyzer.load(key: $0, projectRoot: root) }) == nil {
                unmeasured.append(media.id)
            }
            if media.hasAudio != false,
                (try? await rawTranscript(media, url: url, root: root, workspace: workspace)) == nil
            {
                untranscribed.append(media.id)
            }
        }
        return (unmeasured, untranscribed)
    }
}
