import BashCutAutomation
import BashCutEngine
import BashCutPlugins
import BashCutProject
import Foundation

/// The host of a session with no app (spec 15 §2.2): no window, no preview, no approval sheet. Agent edits follow the
/// app's Agents can edit setting; a privileged request runs only when the app's auto-approve setting allows it.
@MainActor public final class HeadlessSessionHost: SessionHost {
    public let kind = SessionHostKind.headless
    public let sessionSettings: SessionSettings
    public var capabilities: CapabilityService?
    public var viewState: SessionViewState? { nil }
    /// What `notify` received, newest last.
    public private(set) var messages: [String] = []

    public init(settings: SessionSettings, plugins: CapabilityService? = nil) {
        self.sessionSettings = settings
        self.capabilities = plugins
    }

    public func prepareEdit(_ edit: SessionEdit) throws -> PreparedEdit {
        try ensureAgentsCanEdit(edit.author)
        return PreparedEdit(edit.operation)
    }

    public func prepareStep(undo: Bool, author: Author) throws -> Any? {
        try ensureAgentsCanEdit(author)
        return nil
    }

    public func sessionDidCommit(_ commit: SessionCommit) {
        DebugLog.write(.edit, "headless \(commit.kind) by \(commit.author) rev \(commit.before.revision): \(commit.label)")
    }

    /// Runs `action` at once when the app's settings approve privileged actions automatically; otherwise there is
    /// nobody to ask, so the request fails with `permission`.
    public func approve(_ request: ApprovalRequest, action: @escaping @MainActor () throws -> Void) throws -> ApprovalOutcome {
        guard sessionSettings.agentActionsAutoApproved else {
            throw RPCFailure(
                -32001, "\(request.method) needs approval and no BashCut app is open to ask; run it in the app, or turn "
                    + "on automatic approval in BashCut Settings › Agents")
        }
        try action()
        return ApprovalOutcome(autoApproved: true, policy: "app-settings")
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

    private func ensureAgentsCanEdit(_ author: Author) throws {
        guard author.isAgent, !sessionSettings.agentsCanEdit else { return }
        throw RPCFailure(-32001, "Agent edits are off in BashCut Settings; turn them on in the app")
    }
}
