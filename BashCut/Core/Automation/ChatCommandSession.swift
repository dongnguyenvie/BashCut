import BashCutProject
import Foundation

/// The chat command boundary. New commands are unavailable until explicitly reviewed here.
@MainActor public final class ChatCommandSession {
    public static let allowedMethods: Set<String> = [
        "context.get", "project.get", "project.save", "project.format", "timeline.get", "timeline.apply",
        "timeline.undo", "timeline.redo", "timeline.move", "timeline.move-items", "timeline.close-gap", "media.list", "media.import",
        "timeline.cut-range", "transcript.cut",
        "media.proxy", "media.place", "review.run", "captions.export", "transcript.words", "captions.import", "captions.words",
        "captions.generate", "export.status", "export.start", "export.otio", "export.fcpxml", "plugins.list", "plugins.actions",
        "plugins.hooks", "plugins.options", "jobs.status", "jobs.cancel", "layers.add", "layers.set",
        "adjustment.add", "schema.get",
        "clip.motion", "clip.keyframe", "clip.volume", "clip.reverse", "clip.freeze", "clip.reframe", "text.line-style", "clip.backdrop",
        "clip.transition",
        "beats.detect", "image.generate", "image.generate-list", "image.style", "image.disclose",
        "voice.speak", "voice.lines", "voice.place", "voice.use", "voice.clone-list",
        "audio.measure", "media.sync", "media.analyze", "media.analysis", "media.cuts", "media.transcribe",
        "media.transcript", "media.speech-map", "media.describe", "media.description",
        "media.frames", "media.frame", "media.strip", "media.inventory", "media.digest", "review.sync",
        "review.window", "timeline.sheet", "color.measure", "audio.mix-measure",
        "beats.grid", "audio.energy", "media.subjects", "media.ocr", "speech.rate", "narration.windows",
        "voice.check", "voice.fit", "captions.align", "captions.group", "platforms.get",
        "project.data", "project.set-data", "plan.check", "plan.apply",
        "review.accept", "review.verify", "review.packet", "review.compare",
        "review.coverage", "script.check", "media.resolve-range", "captions.find", "captions.replace", "captions.style",
        "music.replace",
        "selects.list", "selects.set", "selects.place",
        "project.derive", "variants.create", "variants.list", "variants.diff", "export.cover", "export.chapters",
        "export.history", "export.link", "project.history", "outcomes.import", "outcomes.map",
        "workflow.gates", "workflow.set-gates", "checkpoint.request", "checkpoint.status", "run.log", "run.append",
        "run.checklist", "run.status",
        "storage.get", "ui.select", "ui.view", "ui.action", "ui.seek", "ui.frame", "ui.frames", "luts.import",
        "fonts.list", "fonts.import",
        "knowledge.get", "knowledge.memo", "knowledge.lessons", "knowledge.add-lesson", "knowledge.update-lesson",
        "knowledge.remove-lesson", "knowledge.prefs", "knowledge.set-pref", "knowledge.facts",
        "knowledge.set-fact", "knowledge.split-memo", "knowledge.proposals", "knowledge.history", "knowledge.verdicts", "knowledge.claims",
        "knowledge.set-claim",
        "skills.list",
        "skills.get", "skills.propose",
        "library.list", "library.get", "library.favorite", "library.stats", "library.add", "library.update",
        "library.remove", "library.apply", "library.place", "library.save-selection", "library.move", "library.analyze",
        "library.preview", "library.search", "library.generate", "plugins.view", "plugins.view-event",
    ]
    /// The `ui.action` actions chat agents may run: pointing the user at media or a library panel.
    public static let allowedUIActions: Set<String> = ["source", "panel"]
    private var token: String?

    public init() {}

    /// Whether `method` with `params` is allowed for a session that may call `methods` and the `actions` of ui.action.
    public static func allows(_ method: String, params: [String: JSONValue], methods: Set<String>, actions: Set<String>) -> Bool {
        guard methods.contains(method) else { return false }
        return method != "ui.action" || params["action"]?.string.map(actions.contains) == true
    }

    /// Whether this session's commands run with `token`.
    public func owns(_ token: String) -> Bool { self.token == token }

    public func revoke(in registry: CommandRegistry) {
        if let token { registry.revoke(token) }
        token = nil
    }

    public func perform(
        _ method: String, params: [String: JSONValue], allowEdits: Bool, registry: CommandRegistry
    ) async -> RPCResponse {
        // Check every host call, including reads and calls rejected by the allow-list.
        if !allowEdits { revoke(in: registry) }
        let id = JSONValue.string(UUID().uuidString)
        guard Self.allows(method, params: params, methods: Self.allowedMethods, actions: Self.allowedUIActions) else {
            return RPCResponse(id: id, error: RPCFailure(-32601, "Chat agents cannot run \(method)").typed)
        }
        if token == nil, allowEdits { token = registry.issueToken(author: .agent) }
        return await registry.handle(RPCRequest(id: id, method: method, params: params, token: token))
    }
}
