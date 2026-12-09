import BashCutAutomation
import BashCutEngine
import BashCutPlugin
import BashCutPlugins
import BashCutProject
import BashCutServices
import Foundation

/// The job a capability call runs as: what it calls and who asked.
public struct CapabilityTurn {
    public let capability: String
    public let method: String
    public let author: Author
    public var detail: String?
    public let requestID: String?

    public init(capability: String, method: String, author: Author, detail: String? = nil, requestID: String?) {
        self.capability = capability
        self.method = method
        self.author = author
        self.detail = detail
        self.requestID = requestID
    }
}

/// Capability jobs (spec 15 §7.1 step 6): a command that calls a plugin provider starts a job, one at a time per
/// capability (#507), with `requestId` reuse and `dryRun` (P2-G4); a missing provider fails the call with
/// `capability_missing` (P2-G5). Both hosts run them; the app also shows a placeholder and tells plugin hooks.
public extension ProjectSession {
    /// The project's speech language; empty when not set (providers detect it, context get reports null).
    var contentLanguage: String { project["contentLanguage"]?.string ?? "" }

    /// The host's capability providers.
    func capabilityService() throws -> CapabilityService {
        guard let service = host?.capabilities else {
            throw RPCFailure(-32000, "This host runs no plugins", category: .hostUnsupported)
        }
        return service
    }

    /// A plugin's option values for this project: project values over user values over defaults; secrets only with
    /// `revealSecrets` (requests to the plugin).
    func pluginOptionValues(_ plugin: InstalledPlugin, revealSecrets: Bool = false) -> [String: JSONValue] {
        guard let trust = host?.capabilities?.trust else { return [:] }
        return PluginOptionPolicy.values(
            plugin, trust: trust, secrets: PluginSecretStore(),
            projectValues: project["pluginOptions"]?.object[plugin.id]?.object ?? [:],
            projectRoot: fileURL?.deletingLastPathComponent(), revealSecrets: revealSecrets)
    }

    /// Runs one call of `capability` through the host, which refuses a second call of it while one runs.
    func runningCapability<T>(_ capability: String, _ body: () async throws -> T) async throws -> T {
        guard let host else { throw CancellationError() }
        return try await host.runningCapability(capability, body)
    }

    /// The project folder, the media and its file, for a capability call on `mediaID`.
    func capabilityMedia(_ mediaID: String) throws -> (URL, Media, URL) {
        guard let root = fileURL?.deletingLastPathComponent() else {
            throw ProjectError.invalid("Open a saved project first")
        }
        guard let media = project.media.first(where: { $0.id == mediaID }) else {
            throw ProjectError.invalid("Unknown media \(mediaID)")
        }
        let url = try MediaPathResolver.resolve(media.path, projectRoot: root, workspaceRoot: workspace)
        return (root, media, url)
    }

    /// Throws when the project was reverted or reopened since `generation`, so a job's late edit is dropped.
    func ensureGeneration(_ generation: UUID) throws {
        guard generation == self.generation else { throw CancellationError() }
    }

    // MARK: Jobs

    /// The job an earlier request with the same `requestID` started (P2-G4), as `{job, state, reused}`.
    func reusedJob(_ method: String, requestID: String?) -> JSONValue? {
        guard let requestID, let job = jobs.job(method: method, requestID: requestID) else { return nil }
        return .object(["job": .string(job.id), "state": .string(job.state.rawValue), "reused": .bool(true)])
    }

    /// Runs `work` with plugin calls frozen instead of sent (P2-G4) and returns the first request it would send.
    /// `requestID` goes into the request as `requestId`, as in a real run.
    func capabilityDryRun(
        requestID: String? = nil, _ work: @MainActor (ProjectSession) async throws -> JSONValue
    ) async throws -> JSONValue {
        do {
            let call = PluginCallContext(requestID: requestID, dryRun: true)
            _ = try await PluginCallContext.$current.withValue(call) { try await work(self) }
        } catch let dryRun as PluginDryRun {
            return .object(["dryRun": .bool(true), "request": dryRun.request])
        }
        throw RPCFailure(-32602, "This request would not call a plugin provider")
    }

    /// Starts a provider job for `method`. With `arguments`, its `requestId` returns the job an earlier request with
    /// the same ID started, and `dryRun` returns the request the provider would get, without running (D8).
    func startCapabilityJob(
        _ method: String, author: Author, arguments: CommandArguments? = nil, requestID: String? = nil,
        work: @escaping @MainActor (ProjectSession) async throws -> JSONValue
    ) async throws -> JSONValue {
        let requestID = requestID ?? arguments?.optionalString("requestId")
        if arguments?.bool("dryRun") == true { return try await capabilityDryRun(requestID: requestID, work) }
        if let reused = reusedJob(method, requestID: requestID) { return reused }
        guard let root = fileURL?.deletingLastPathComponent() else { throw RPCFailure(-32602, "Open a saved project first") }
        // Fail the call, not a job a moment later, when nothing could serve it (P2-G5; health is checked in the job).
        if let capability = CommandCatalog.capabilities[method] {
            let report = try capabilityService().capabilityStatus(capability, projectRoot: root)
            if !report.available { throw CapabilityUnavailable(report) }
        }
        guard !conflict else { throw RPCFailure(-32003, "The project has a file conflict; retry later", category: .fileConflict) }
        let jobWork: @MainActor (JobReporter) async throws -> JSONValue = { [weak self] reporter in
            guard let self else { throw CancellationError() }
            return try await JobReporter.$current.withValue(reporter) { try await work(self) }
        }
        let finished: @MainActor (Result<JSONValue, any Error>) -> Void = { [weak self] outcome in
            guard case .failure(let error) = outcome, !JobCenter.isCancellation(error) else { return }
            self?.host?.notify(method + ": " + error.localizedDescription)
        }
        host?.notify(author.rawValue.capitalized + ": " + method)
        let id: String, queued: Bool
        if let capability = CommandCatalog.capabilities[method] {
            (id, queued) = startCapabilityTurn(
                CapabilityTurn(capability: capability, method: method, author: author, requestID: requestID),
                work: jobWork, finished: finished)
        } else {
            (id, queued) = (jobs.start(method, author: author, requestID: requestID, work: jobWork, finished: finished), false)
        }
        host?.capabilityJobStarted(id, method: method, author: author, arguments: arguments) { [weak self] in
            guard let self else { return nil }
            return try await startCapabilityJob(method, author: author, work: work).object["job"]?.string
        }
        return .object(["job": .string(id), "state": .string(queued ? "queued" : "running")])
    }

    /// Starts a job that calls `capability`, one at a time: a second request queues behind the first instead of
    /// failing busy, so the agent waits on both job IDs rather than polling and retrying. `queued` when it waits.
    func startCapabilityTurn(
        _ request: CapabilityTurn, work: @escaping @MainActor (JobReporter) async throws -> JSONValue,
        finished: @escaping @MainActor (Result<JSONValue, any Error>) -> Void
    ) -> (id: String, queued: Bool) {
        let capability = request.capability
        let previous = capabilityTurns[capability]
        let id = jobs.enqueue(request.method, author: request.author, detail: request.detail, requestID: request.requestID)
        let turn = Task { @MainActor [weak self] in
            await previous?.value
            while self?.host?.isCapabilityBusy(capability) == true { guard await Self.pause() else { return } }
            guard self?.jobs.job(id)?.state == .queued else { return }
            self?.jobs.run(id, work: work, finished: finished)
            while self?.jobs.job(id)?.isActive == true { guard await Self.pause() else { return } }
        }
        capabilityTurns[capability] = turn
        Task { @MainActor [weak self] in
            await turn.value
            if self?.capabilityTurns[capability] == turn { self?.capabilityTurns[capability] = nil }
        }
        return (id, previous != nil || host?.isCapabilityBusy(capability) == true)
    }

    /// Waits before a turn checks again; false once the turn is cancelled, so it stops instead of spinning.
    private static func pause() async -> Bool {
        do {
            try await Task.sleep(for: .milliseconds(200))
            return true
        } catch {
            return false
        }
    }

    // MARK: Calls

    /// Transcribes one project media item and imports its captions as one undoable edit. The whole file is
    /// transcribed once and kept as its source transcript (`media.transcribe`); later calls place captions from it
    /// unless `fresh`, or when it was made in another language or by another provider than `provider`.
    /// With `range` (source seconds), only that stretch is replaced; without a stored transcript only that stretch
    /// is transcribed (and not kept). Returns how the words were found: `stored`, `transcribed` or `range`.
    @discardableResult
    func generateCaptions(
        mediaID: String, replace: Bool, provider: String? = nil, wordStyle: String? = nil,
        range: ClosedRange<Double>? = nil, fresh: Bool = false, author: Author = .user
    ) async throws -> String {
        let generation = generation
        let phrases: [SubRip.Cue], words: [CaptionWords.Timed], provenance: [String: JSONValue], how: String
        if !fresh, let stored = try await reusableTranscript(mediaID, provider: provider) {
            (phrases, words, provenance, how) = (stored.phrases, stored.words, stored.provider, "stored")
        } else if range == nil {
            let transcript = try await transcribeSource(mediaID, provider: provider)
            (phrases, words, provenance, how) = (transcript.phrases, transcript.words, transcript.provider, "transcribed")
        } else {
            let generated = try await transcribe(mediaID, provider: provider, range: range)
            (phrases, words, provenance, how) = (
                try SubRip.cues(generated.text), generated.words, generated.provenance.json, "range"
            )
        }
        try ensureGeneration(generation)
        // The file the words were heard in, so review can say when it changes later (P2-G6).
        var keyed = provenance
        if let key = sourceKey(mediaID) { keyed["sourceKey"] = .string(key) }
        try commit(
            project.importingCues(
                phrases, replace: replace, provenance: keyed, media: mediaID, words: words, wordStyle: wordStyle,
                range: range),
            label: "Generate captions", author: author)
        host?.pluginEvent(.captionsGenerated, [
            "media": .string(mediaID), "provider": .object(provenance), "rev": .integer(project.revision),
        ])
        return how
    }

    /// Runs `captions.transcribe` on one media (or the `range` of it, in source seconds).
    func transcribe(
        _ mediaID: String, provider: String?, range: ClosedRange<Double>? = nil
    ) async throws -> GeneratedPluginCaptions {
        let (root, _, url) = try capabilityMedia(mediaID)
        let service = try capabilityService()
        let language = contentLanguage
        let preferred = provider ?? project.preferredProvider(for: "captions.transcribe")
        return try await runningCapability("captions.transcribe") {
            try await service.transcribe(
                mediaURL: url, language: language, range: range, preferredProvider: preferred, projectRoot: root,
                outputRoot: root.appendingPathComponent("subtitles/generated", isDirectory: true))
        }
    }

    /// Detects beats in an audio media item and maps them through its timeline items to integer frames.
    func detectBeats(mediaID: String, provider: String? = nil, author: Author = .user) async throws {
        let (root, media, url) = try capabilityMedia(mediaID)
        guard media["kind"] == .string("audio") else {
            throw ProjectError.invalid("Beat detection requires an audio media item")
        }
        let generation = generation
        let service = try capabilityService()
        let preferred = provider ?? project.preferredProvider(for: "audio.beats")
        let generated = try await runningCapability("audio.beats") {
            try await service.detectBeats(mediaURL: url, preferredProvider: preferred, projectRoot: root)
        }
        try ensureGeneration(generation)
        var frames = Set<Int>()
        for item in project.tracks.flatMap(\.items) where item.mediaID == media.id {
            let sourceStart = Double(item.sourceIn) / media.fps.value
            let sourceEnd = sourceStart + item.sourceSeconds(afterFrames: item.duration, fps: project.fps)
            for second in generated.beatSeconds where second >= sourceStart && second <= sourceEnd {
                // Through trim, speed and any speed ramp.
                let frame = item.at + Int(item.timelineFrames(atSourceSeconds: second - sourceStart, fps: project.fps).rounded())
                if frame >= item.at && frame <= item.end { frames.insert(frame) }
            }
        }
        guard !frames.isEmpty else {
            throw ProjectError.invalid("Insert the selected audio into the timeline before detecting beats")
        }
        try commit(
            .setBeatGrid(
                media: media.id, bpm: generated.bpm, frames: frames.sorted(),
                provenance: generated.provenance.json.merging(
                    sourceKey(media.id).map { ["sourceKey": .string($0)] } ?? [:]) { _, new in new }),
            label: "Detect beats", author: author)
        do {
            try storeBeatGrid(generated, url: url, root: root)
        } catch {
            DebugLog.error(.project, "beat grid not kept", error: error)
        }
        host?.pluginEvent(.beatsDetected, [
            "media": .string(media.id), "bpm": .number(generated.bpm), "beats": .integer(frames.count),
        ])
    }

    /// Keeps the provider's whole beat grid for the file (P0-B10), read by `beats.grid`.
    func storeBeatGrid(_ generated: GeneratedBeatGrid, url: URL, root: URL) throws {
        let key = try Self.beatKey(url)
        let record: JSONValue = .object([
            "version": .integer(1), "key": .string(key), "bpm": .number(generated.bpm),
            "beatsSeconds": .array(generated.beatSeconds.map(JSONValue.number)), "grid": .object(generated.grid),
            "provider": .object(generated.provenance.json),
            "measuredAt": .string(ISO8601DateFormatter().string(from: Date())),
        ])
        try ProjectCache.store(record, .beats, key: key, projectRoot: root)
    }

    /// Loudness, loudness range and speech-band shares of one media item.
    func measureAudio(mediaID: String, provider: String? = nil, curve: Bool = false) async throws -> JSONValue {
        let (root, media, url) = try capabilityMedia(mediaID)
        let service = try capabilityService()
        let preferred = provider ?? project.preferredProvider(for: "audio.loudness")
        let generated = try await runningCapability("audio.loudness") {
            try await service.analyzeLoudness(
                mediaURL: url, bands: true, curve: curve, preferredProvider: preferred, projectRoot: root)
        }
        guard case .object(var fields) = generated.measurement.json else { return generated.measurement.json }
        fields["media"] = .string(media.id)
        fields["seconds"] = .number((Double(media.frames) / media.fps.value * 100).rounded() / 100)
        fields["provider"] = .object(generated.provenance.json)
        return .object(fields)
    }

    /// The offset between two recordings of one moment: time in `otherID` = time in `mediaID` + offsetSeconds.
    /// With `itemID` (a clip of `mediaID`), also the source frame of `otherID` matching the clip's in-point.
    func syncMedia(mediaID: String, otherID: String, itemID: String? = nil, provider: String? = nil) async throws
        -> JSONValue
    {
        guard mediaID != otherID else { throw ProjectError.invalid("Pick two different media items to sync") }
        let (root, media, url) = try capabilityMedia(mediaID)
        let (_, other, otherURL) = try capabilityMedia(otherID)
        let item = try itemID.map { id in
            guard let item = project.tracks.flatMap(\.items).first(where: { $0.id == id }) else {
                throw ProjectError.invalid("Unknown item \(id)")
            }
            guard item.mediaID == media.id else { throw ProjectError.invalid("Item \(id) is not a clip of \(media.id)") }
            return item
        }
        let service = try capabilityService()
        let preferred = provider ?? project.preferredProvider(for: "audio.sync")
        let generated = try await runningCapability("audio.sync") {
            try await service.syncAudio(mediaURL: url, otherURL: otherURL, preferredProvider: preferred, projectRoot: root)
        }
        func match(_ value: GeneratedAudioSync.Match) -> JSONValue {
            .object(["offsetSeconds": .number(value.offsetSeconds), "correlation": .number(value.correlation)])
        }
        var fields: [String: JSONValue] = [
            "media": .string(media.id), "to": .string(other.id),
            "offsetSeconds": .number(generated.match.offsetSeconds), "correlation": .number(generated.match.correlation),
            "halves": .array(generated.halves.map(match)), "steady": .bool(generated.isSteady),
            "reliable": .bool(generated.match.correlation >= 0.4 && generated.isSteady),
            "meaning": .string("time in \(other.id) = time in \(media.id) + offsetSeconds"),
            "provider": .object(generated.provenance.json),
        ]
        if let overlap = generated.overlap {
            fields["overlapSeconds"] = .array([.number(overlap.lowerBound), .number(overlap.upperBound)])
        }
        if let item {
            let seconds = Double(item.sourceIn) / media.fps.value + generated.match.offsetSeconds
            let frame = Int((seconds * other.fps.value).rounded())
            fields["item"] = .object([
                "item": .string(item.id), "at": .integer(item.at),
                "otherSourceIn": .integer(frame), "otherSourceSeconds": .number((seconds * 1000).rounded() / 1000),
                "inside": .bool(frame >= 0 && frame < other.frames),
            ])
        }
        return .object(fields)
    }

    // MARK: Source transcripts

    /// What was said in each source media, in its own seconds (P0-A2): `media.transcribe` runs `captions.transcribe`
    /// once per file and keeps the result by file content; `media.transcript` reads it; `captions.generate` places
    /// captions from it; `transcript.words --heard` maps it through the clips.
    nonisolated static func transcriptKey(_ url: URL) async throws -> String {
        try SourceTranscript.cacheKey(for: url)
    }

    /// The stored transcript when it is in the content language (any, while the project has none: it then holds the
    /// language heard) and, when `provider` is given, made by it (the provider or its plugin).
    func reusableTranscript(_ mediaID: String, provider: String?) async throws -> SourceTranscript? {
        guard let stored = try await storedTranscript(mediaID), contentLanguage.isEmpty || stored.language == contentLanguage
        else { return nil }
        if let provider, ![stored.provider["provider"], stored.provider["plugin"]].contains(.string(provider)) {
            return nil
        }
        return stored
    }

    /// Transcribes the whole of `mediaID` and keeps the result.
    func transcribeSource(_ mediaID: String, provider: String?) async throws -> SourceTranscript {
        let source = try analysisSource(mediaID)
        let key = try await Self.transcriptKey(source.url)
        let generated = try await transcribe(mediaID, provider: provider)
        // A project without a content language keeps the language the provider heard, so it can be set from it.
        let transcript = SourceTranscript(
            key: key, language: contentLanguage.isEmpty ? generated.language ?? "" : contentLanguage,
            provider: generated.provenance.json,
            transcribedAt: ISO8601DateFormatter().string(from: Date()), phrases: try SubRip.cues(generated.text),
            words: generated.words)
        try ProjectCache.store(transcript, .transcripts, key: key, projectRoot: source.root)
        return transcript
    }

    /// Transcribes the listed media (every video and audio media when nil) one after another, reusing stored
    /// transcripts unless `force`.
    func startMediaTranscribe(
        mediaID: String?, provider: String?, force: Bool, author: Author, arguments: CommandArguments? = nil
    ) async throws -> JSONValue {
        let selected = try mediaID.map { [try analysisSource($0).media] } ?? project.media.filter { !$0.isImage }
        return try await startCapabilityJob("media.transcribe", author: author, arguments: arguments) { session in
            var results: [JSONValue] = []
            for media in selected {
                try Task.checkCancellation()
                var row: [String: JSONValue] = ["media": .string(media.id)]
                do {
                    if !force, let stored = try await session.reusableTranscript(media.id, provider: provider) {
                        row["status"] = .string("reused")
                        row["overview"] = stored.overviewJSON
                    } else {
                        row["overview"] = try await session.transcribeSource(media.id, provider: provider).overviewJSON
                        row["status"] = .string("transcribed")
                    }
                } catch let error where !JobCenter.isCancellation(error) && selected.count > 1 {
                    // One file without speech or missing does not stop the others.
                    row["status"] = .string("failed")
                    row["error"] = .string(error.localizedDescription)
                }
                results.append(.object(row))
            }
            return .object(["media": .array(results)])
        }
    }
}

// MARK: Automation

extension ProjectSession {
    func registerCapabilityCommands(_ commands: inout SessionCommands) {
        commands.handleAuthored("captions.generate") { session, arguments, author in
            let media = try arguments.string("media")
            let replace = arguments.bool("replace")
            let provider = arguments.optionalString("provider")
            let wordStyle = arguments.optionalString("wordStyle").flatMap { $0 == "none" ? nil : $0 }
            let from = arguments.optionalDouble("from"), to = arguments.optionalDouble("to")
            var range: ClosedRange<Double>?
            if from != nil || to != nil {
                let lower = from ?? 0, upper = to ?? 86_400
                guard upper > lower else { throw RPCFailure(-32602, "to must be after from") }
                range = lower...upper
            }
            let fresh = arguments.bool("fresh")
            return try await session.startCapabilityJob("captions.generate", author: author, arguments: arguments) { session in
                let words = try await session.generateCaptions(
                    mediaID: media, replace: replace, provider: provider, wordStyle: wordStyle, range: range,
                    fresh: fresh, author: author)
                return .object(["rev": .integer(session.project.revision), "transcript": .string(words)])
            }
        }
        commands.handleAuthored("media.transcribe") { session, arguments, author in
            try await session.startMediaTranscribe(
                mediaID: arguments.optionalString("media"), provider: arguments.optionalString("provider"),
                force: arguments.bool("force"), author: author, arguments: arguments)
        }
        commands.handleAuthored("audio.measure") { session, arguments, author in
            let provider = arguments.optionalString("provider")
            if arguments.bool("timeline") {
                return try await session.startCapabilityJob("audio.measure", author: author, arguments: arguments) { session in
                    try await session.measureTimelineAudio(provider: provider)
                }
            }
            guard let media = arguments.optionalString("media") else { throw RPCFailure(-32602, "Give media, or timeline") }
            let curve = arguments.bool("curve")
            return try await session.startCapabilityJob("audio.measure", author: author, arguments: arguments) { session in
                try await session.measureAudio(mediaID: media, provider: provider, curve: curve)
            }
        }
        commands.handleAuthored("audio.mix-measure") { session, arguments, author in
            let provider = arguments.optionalString("provider")
            let near = arguments.optionalDouble("nearSeconds") ?? 1
            return try await session.startCapabilityJob("audio.mix-measure", author: author, arguments: arguments) { session in
                try await session.measureMix(provider: provider, nearSeconds: near)
            }
        }
        commands.handleAuthored("media.sync") { session, arguments, author in
            let media = try arguments.string("media")
            let other = try arguments.string("to")
            let item = arguments.optionalString("item")
            let provider = arguments.optionalString("provider")
            guard media != other else { throw RPCFailure(-32602, "Pick two different media items to sync") }
            return try await session.startCapabilityJob("media.sync", author: author, arguments: arguments) { session in
                try await session.syncMedia(mediaID: media, otherID: other, itemID: item, provider: provider)
            }
        }
        commands.handleAuthored("beats.detect") { session, arguments, author in
            let media = try arguments.string("media")
            let provider = arguments.optionalString("provider")
            return try await session.startCapabilityJob("beats.detect", author: author, arguments: arguments) { session in
                try await session.detectBeats(mediaID: media, provider: provider, author: author)
                return .object([
                    "rev": .integer(session.project.revision),
                    "bpm": session.project.beatBPM.map(JSONValue.number) ?? .null,
                    "beats": .integer(session.project.beatFrames.count),
                    "grid": session.storedBeatGridOrNil(media)?.object["grid"] ?? .null,
                ])
            }
        }
    }

    /// The stored beat grid of `mediaID`, or nil when it is not stored or unreadable.
    func storedBeatGridOrNil(_ mediaID: String) -> JSONValue? {
        do {
            return try storedBeatGrid(mediaID)
        } catch {
            DebugLog.error(.project, "beat grid unreadable", error: error)
            return nil
        }
    }
}
