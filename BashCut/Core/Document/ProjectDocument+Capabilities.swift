import AVFoundation
import BashCutAutomation
import BashCutEngine
import BashCutPlugin
import BashCutPlugins
import BashCutProject
import BashCutServices
import BashCutSession
import Foundation

extension ProjectDocument {
    /// The project's speech language; empty when not set (providers detect it, context get reports null).
    var contentLanguage: String { session.contentLanguage }

    // MARK: Shared actions for native panels and automation

    @discardableResult
    func generateCaptions(
        mediaID: String, replace: Bool, provider: String? = nil, wordStyle: String? = nil,
        range: ClosedRange<Double>? = nil, fresh: Bool = false, author: Author = .user
    ) async throws -> String {
        try await session.generateCaptions(
            mediaID: mediaID, replace: replace, provider: provider, wordStyle: wordStyle, range: range, fresh: fresh,
            author: author)
    }

    func transcribe(
        _ mediaID: String, provider: String?, range: ClosedRange<Double>? = nil
    ) async throws -> GeneratedPluginCaptions {
        try await session.transcribe(mediaID, provider: provider, range: range)
    }

    func detectBeats(mediaID: String, provider: String? = nil, author: Author = .user) async throws {
        try await session.detectBeats(mediaID: mediaID, provider: provider, author: author)
    }

    func capabilityMedia(_ mediaID: String) throws -> (URL, Media, URL) { try session.capabilityMedia(mediaID) }

    /// `cloneConsent`: the person asking agreed to clone a voice; the Voice panel passes it for the user, agents only
    /// when told to.
    func generateVoiceTakes(
        text: String, count: Int = 3, provider: String? = nil, cloneConsent: Bool = false, voice: String? = nil
    ) async throws -> [GeneratedVoiceTake] {
        guard let root = fileURL?.deletingLastPathComponent() else {
            throw ProjectError.invalid("Open a project before generating voiceover")
        }
        let session = sessionID
        // A preset or saved clone asked for, else the project's clone, else the plugin's own voice option (#532); a
        // project without a content language speaks in the clone's language.
        let resolved = try resolveVoice(voice, provider: provider)
        let language = contentLanguage.isEmpty ? resolved.choice?.cloneLanguage ?? "" : contentLanguage
        let takes = try await plugins.running("voice.synthesize") {
            try await plugins.service.synthesizeVoiceTakes(
                text: text, language: language, count: count,
                preferredProvider: resolved.provider ?? project.preferredProvider(for: "voice.synthesize"),
                projectRoot: root, outputRoot: root.appendingPathComponent("voiceover/generated", isDirectory: true),
                cloneConsent: cloneConsent, voice: resolved.choice)
        }
        guard session == sessionID else {
            CapabilityService.discardVoiceTakes(takes)
            throw CancellationError()
        }
        return takes
    }

    /// Inserts one generated take on the Voiceover track and returns the new item ID.
    @discardableResult
    func insertVoiceTake(
        _ asset: GeneratedPluginAsset, at frame: Int? = nil, voice: [String: JSONValue]? = nil, author: Author = .user
    ) async throws -> String {
        try await insertVoiceTake(
            VoiceTakeFile(asset, voice: voice), at: frame, voice: voice, author: author)
    }

    /// Inserts a take file with its recorded provenance on the Voiceover track and returns the new item ID.
    @discardableResult
    func insertVoiceTake(
        _ take: VoiceTakeFile, at frame: Int?, voice: [String: JSONValue]?, author: Author
    ) async throws -> String {
        guard let root = fileURL?.deletingLastPathComponent() else {
            throw ProjectError.invalid("Open a project before generating voiceover")
        }
        let session = sessionID
        let mediaAsset = AVURLAsset(url: take.url)
        let duration = try await mediaAsset.load(.duration)
        let hasAudio = try await !mediaAsset.loadTracks(withMediaType: .audio).isEmpty
        try ensureSession(session)
        let frames = Int((duration.seconds * project.fps.value).rounded(.down))
        guard frames > 0, hasAudio else { throw ProjectError.invalid("Voice plugin output is not a valid audio file") }
        let start = frame ?? playhead
        guard start >= 0 else { throw ProjectError.invalid("Voiceover start frame must not be negative") }
        let mediaID = UUID().uuidString
        let media = Media(fields: [
            "id": .string(mediaID), "path": .string(Self.relativePath(take.url, root: root)),
            "kind": .string("audio"), "fps": project.fps.json, "frames": .integer(frames),
            "generatedBy": .object(take.generatedBy), "provenance": take.provenance,
        ])
        var item = Item(media: mediaID, at: start, duration: frames)
        if let voice { item["voice"] = .object(voice) }
        let track = try project.requireTrack(role: TrackRole.voiceover, kind: "audio")
        try commit(
            .group(
                label: "Generate voiceover", author: author,
                ops: [.addMedia(media), .insert(track: track.id, item: item)]),
            label: "Generate voiceover", author: author)
        selectedID = item.id
        selectedTrackID = track.id
        emitPluginEvent(.voiceGenerated, [
            "item": .string(item.id), "media": .string(mediaID), "path": .string(take.url.path),
        ])
        return item.id
    }

    func sourceKey(_ mediaID: String) -> String? { session.sourceKey(mediaID) }

    func sourceMediaKeys() -> [String: String] { session.sourceMediaKeys() }

    /// A voice take's `provenance` (P2-H8): made by AI, by which provider, for which request and what it was charged.
    static func voiceTakeProvenance(_ asset: GeneratedPluginAsset) -> JSONValue {
        var fields = asset.provenance.json
        fields["origin"] = .string("ai")
        let call = PluginCallContext.current
        if let requestID = call.requestID { fields["requestId"] = .string(requestID) }
        if let charged = call.usage?.json["costUSD"]?.double { fields["charged"] = .number(charged) }
        return .object(fields)
    }

    /// A voice take's `generatedBy`: the provider, plus the hash of the text it says.
    static func voiceProvenance(_ asset: GeneratedPluginAsset, voice: [String: JSONValue]?) -> [String: JSONValue] {
        var fields = asset.provenance.json
        if let hash = voice?["textHash"] { fields["textHash"] = hash }
        return fields
    }

    func ensureSession(_ session: UUID) throws {
        guard session == sessionID else { throw CancellationError() }
    }

    // MARK: Automation

    func registerCapabilityCommands() {
        handle("plugins.list") { document, arguments, _ in try await document.pluginsList(arguments) }
        handle("capabilities.get") { document, arguments, _ in try await document.capabilitiesJSON(arguments) }
    }

    func pluginCatalogJSON(category: PluginCategory? = nil) -> JSONValue {
        let result = plugins.service.catalog(projectRoot: fileURL?.deletingLastPathComponent())
        let listed = result.plugins.filter { category == nil || plugins.category(of: $0) == category }
        return .object([
            "plugins": .array(listed.map { plugin in
                let availability = plugins.currentAvailability(plugin)
                return .object([
                    "id": .string(plugin.id), "name": .string(plugin.manifest.displayName),
                    "category": .string(plugins.category(of: plugin).rawValue),
                    "version": .string(plugin.manifest.version), "apiVersion": .integer(plugin.manifest.apiVersion),
                    "author": plugin.manifest.author?.json ?? .null,
                    "availability": .string(availability.name),
                    "detail": .string(availability.detail),
                    "transport": .string(plugin.manifest.transportKind.rawValue),
                    "source": plugins.origin(of: plugin).map { origin in
                        .object(["url": .string(origin.url), "resolved": origin.resolved.map(JSONValue.string) ?? .null,
                                 "sha256": .string(origin.sha256)])
                    } ?? .null,
                    "linked": plugins.linkTarget(of: plugin).map { .string($0.path) } ?? .null,
                    "hooksEnabled": .bool(plugins.trust.hooksEnabled(plugin)),
                    "actions": .array(plugin.manifest.actions.map { .string($0.id) }),
                    "hooks": .array(plugin.manifest.hooks.map { .string($0.event) }),
                    "options": .array((plugin.manifest.options ?? []).map { .string($0.id) }),
                    "library": .array(plugin.manifest.libraryPacks.map { .string($0.path) }),
                    // Skills it ships (API 7); agents get them only while the plugin is ready.
                    "skills": .array(plugins.skills(of: plugin).map { skill in
                        .object(["name": .string(skill.id), "description": .string(skill.description),
                                 "path": .string(skill.file.path)])
                    }),
                    // API 8: the rail panel, its views, required plugins and capabilities it invokes.
                    "container": plugin.manifest.container.map { _ in .string(plugin.manifest.containerTitle) } ?? .null,
                    "views": .array(plugin.manifest.views.map { .string($0.id) }),
                    "requires": plugins.requirementsJSON(plugin),
                    "uses": .array(plugin.manifest.usedCapabilities.map(JSONValue.string)),
                    "providers": .array((plugin.manifest.providers ?? []).map { provider in
                        .object([
                            "id": .string(provider.id), "capability": .string(provider.capability),
                            "name": .string(provider.name), "priority": .integer(provider.priority),
                            "kinds": provider.kinds.map { .array($0.map(JSONValue.string)) } ?? .null,
                            "maxTakes": provider.maxTakes.map(JSONValue.integer) ?? .null,
                        ])
                    }),
                ])
            }),
            "preferences": project["providers"] ?? .object([:]),
            "diagnostics": .array((result.diagnostics + plugins.library.problems).map(JSONValue.string)),
            "running": .array(plugins.calling.sorted().map(JSONValue.string)),
            "hostApiVersion": .integer(PluginAPI.current),
        ])
    }

    /// A capability report with the commands that call it.
    static func capabilityJSON(_ report: CapabilityReport) -> JSONValue {
        var fields = report.json.object
        fields["commands"] = .array(
            CommandCatalog.capabilities.filter { $0.value == report.capability }.keys.sorted().map(JSONValue.string))
        return .object(fields)
    }

    /// The job an earlier request with the same `requestID` started (P2-G4), as `{job, state, reused}`.
    func reusedJob(_ method: String, requestID: String?) -> JSONValue? { session.reusedJob(method, requestID: requestID) }

    /// `ProjectSession.capabilityDryRun` with the document.
    func capabilityDryRun(
        requestID: String? = nil, _ work: @MainActor (ProjectDocument) async throws -> JSONValue
    ) async throws -> JSONValue {
        try await session.capabilityDryRun(requestID: requestID) { _ in try await work(self) }
    }

    /// `ProjectSession.startCapabilityJob` for a job that works on the document.
    func startCapabilityJob(
        _ method: String, author: Author, arguments: CommandArguments? = nil, requestID: String? = nil,
        work: @escaping @MainActor (ProjectDocument) async throws -> JSONValue
    ) async throws -> JSONValue {
        let document: @MainActor (ProjectSession) async throws -> JSONValue = { [weak self] _ in
            guard let self else { throw CancellationError() }
            return try await work(self)
        }
        return try await session.startCapabilityJob(
            method, author: author, arguments: arguments, requestID: requestID, work: document)
    }
}
