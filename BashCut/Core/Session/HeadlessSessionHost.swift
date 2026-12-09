import BashCutAutomation
import BashCutEngine
import BashCutPlugins
import BashCutProject
import BashCutServices
import Foundation

/// The host of a session with no app (spec 15 §2.2): no window, no preview, no approval sheet. Agent edits follow the
/// app's Agents can edit setting; a privileged request runs only when a launch flag, the project's headless policy
/// or the app's auto-approve setting allows it (§5).
@MainActor public final class HeadlessSessionHost: SessionHost {
    public let kind = SessionHostKind.headless
    public let sessionSettings: SessionSettings
    public var capabilities: CapabilityService?
    public var viewState: SessionViewState? { nil }
    public var pluginLibrary: (items: [LibraryItem], roots: [String: URL]) { ([], [:]) }

    public func select(_ ids: [String], track: String?) {}
    public func libraryDidChange() {}
    public func projectFontAdded(root: URL) {}
    /// The flags and project folder privileged requests are decided by; nil refuses all but the app's auto-approve.
    public let policy: HeadlessPolicy?
    /// Where approvals and refusals are audited.
    public weak var registry: CommandRegistry?
    /// What `notify` received, newest last.
    public private(set) var messages: [String] = []

    public init(
        settings: SessionSettings, policy: HeadlessPolicy? = nil, registry: CommandRegistry? = nil,
        plugins: CapabilityService? = nil
    ) {
        self.sessionSettings = settings
        self.policy = policy
        self.registry = registry
        self.capabilities = plugins
    }

    public func prepareEdit(_ edit: SessionEdit) throws -> PreparedEdit {
        try ensureAgentsCanEdit(edit.author)
        return PreparedEdit(edit.operation)
    }

    /// Nothing runs beside agent requests headless, so the host is never busy.
    public func ensureEditable(author: Author) throws {}

    /// No attached scope headless.
    public func agentScopePreview(_ operation: EditOperation, author: Author) -> JSONValue? { nil }

    public func prepareStep(undo: Bool, author: Author) throws -> Any? {
        try ensureAgentsCanEdit(author)
        return nil
    }

    public func sessionDidCommit(_ commit: SessionCommit) {
        DebugLog.write(.edit, "headless \(commit.kind) by \(commit.author) rev \(commit.before.revision): \(commit.label)")
    }

    /// Runs `action` at once when a flag, the project's policy or the app's settings allow the request, after
    /// checking its outputs; otherwise there is nobody to ask, so the request fails with `permission`. Both are
    /// audited.
    public func approve(_ request: ApprovalRequest, action: @escaping @MainActor () throws -> Void) throws -> ApprovalOutcome {
        let policy: String
        do {
            policy = try decide(request)
        } catch {
            registry?.recordApproval(method: request.method, author: request.author, approved: false)
            DebugLog.write(.automation, "headless refused \(request.method): \(error.localizedDescription)")
            throw error
        }
        registry?.recordApproval(method: request.method, author: request.author, approved: true, automatic: true, policy: policy)
        DebugLog.write(.automation, "headless approved \(request.method) by \(policy)")
        try action()
        return ApprovalOutcome(autoApproved: true, policy: policy)
    }

    private func decide(_ request: ApprovalRequest) throws -> String {
        if let policy { return try policy.decide(request, appAutoApproves: sessionSettings.agentActionsAutoApproved) }
        guard sessionSettings.agentActionsAutoApproved else {
            throw RPCFailure(
                -32001, "\(request.method) needs approval and no BashCut app is open to ask; run it in the app, or turn "
                    + "on automatic approval in BashCut Settings › Agents")
        }
        return "app-settings"
    }

    public func notify(_ message: String) {
        messages.append(message)
        DebugLog.write(.automation, "headless: \(message)")
    }

    public func contextFields() async -> [String: JSONValue] {
        [
            "playhead": .null, "selection": .null, "selectedItems": .array([]), "selectedTrack": .null,
            "busy": .bool(false), "knowledge": .null, "scope": .null, "workflow": .null,
            "agentPermissions": .object([
                "edits": .bool(sessionSettings.agentsCanEdit),
                "autoApprove": .bool(sessionSettings.agentActionsAutoApproved),
            ]),
        ]
    }

    /// No preview: the session builds the timeline itself.
    public func previewBuild() async throws -> CompositionSnapshot? { nil }

    /// No still renderer headless (spec 15 §1): the review runs without text contrast, proof windows and sheets.
    public func textContrast(_ rows: [JSONValue]) async throws -> [JSONValue]? { nil }

    public func reviewWindow(frame: Int, span: Int, step: Int) async -> String? { nil }

    public func reviewSheets(to folder: URL) async -> [String] { [] }

    /// No plugins headless yet: a normalized export needs the app's `audio.loudness` provider.
    public func checkExportable(normalizeAudio: Bool) throws {
        if normalizeAudio {
            throw ProjectError.invalid("normalizeAudio needs an audio.loudness plugin, which only the app runs for now")
        }
    }

    /// No plugins headless yet, so no export steps (spec 15 §8).
    public func exportSteps(for presets: [ExportPreset]) -> [ExportStepRun] { [] }

    public func startExportSteps(
        _ steps: [ExportStepRun], name: String, author: Author,
        then export: @escaping @MainActor @Sendable () throws -> JSONValue
    ) throws -> String {
        throw RPCFailure(-32000, "Plugin export steps run only in the app")
    }

    public func exportQueued(_ request: ExportRequest, job: String, queued: Bool, author: Author) {
        notify("export \(job) queued: \(request.output.path)")
    }

    public func exportFinished(_ request: ExportRequest, result: Result<ExportOutcome, any Error>, author: Author) {
        switch result {
        case .success(let outcome): notify("export finished: \(outcome.receipt.url.path)")
        case .failure(let error): notify("export of \(request.output.path) ended: \(error.localizedDescription)")
        }
    }

    public func sessionDidSave(_ url: URL, revision: Int) {
        DebugLog.write(.project, "headless saved \(url.path) rev \(revision)")
    }

    private func ensureAgentsCanEdit(_ author: Author) throws {
        guard author.isAgent, !sessionSettings.agentsCanEdit else { return }
        throw RPCFailure(-32001, "Agent edits are off in BashCut Settings; turn them on in the app")
    }
}
