import BashCutServices
import Foundation

/// The settings a session needs, as one snapshot (spec 15 §5). The app builds it from its `SettingsModel`; a headless
/// host reads the app's defaults (`app.bashcut`) and never writes them. Command-line flags can only narrow it.
public struct SessionSettings: Sendable, Equatable {
    /// The app's defaults domain: its bundle identifier. `BASHCUT_DEFAULTS_DOMAIN` names another one to read, so
    /// process tests run with the app's built-in defaults instead of this Mac's settings.
    public static var appDefaultsDomain: String {
        ProcessInfo.processInfo.environment["BASHCUT_DEFAULTS_DOMAIN"].flatMap { $0.isEmpty ? nil : $0 } ?? "app.bashcut"
    }

    /// Settings › Agents › Agents can edit the project.
    public var agentsCanEdit: Bool
    /// Settings › Agents › Approve privileged actions automatically (also implied by Allow everything).
    public var agentActionsAutoApproved: Bool
    /// The agent workspace, which media outside the project folder resolves against.
    public var workspace: URL?
    public var projectsFolder: URL?
    /// Settings › Workflow sets the strategy gate to skip: a rough cut is logged without a strategy audit.
    public var strategyGateSkipped: Bool
    /// Settings › Plugins › Trust plugins automatically: plugins in the user plugin folder run after they change.
    public var trustsPluginsAutomatically: Bool

    public init(
        agentsCanEdit: Bool, agentActionsAutoApproved: Bool, workspace: URL? = nil, projectsFolder: URL? = nil,
        strategyGateSkipped: Bool = false, trustsPluginsAutomatically: Bool = false
    ) {
        self.agentsCanEdit = agentsCanEdit
        self.agentActionsAutoApproved = agentActionsAutoApproved
        self.workspace = workspace
        self.projectsFolder = projectsFolder
        self.strategyGateSkipped = strategyGateSkipped
        self.trustsPluginsAutomatically = trustsPluginsAutomatically
    }

    @MainActor public init(_ settings: SettingsModel) {
        self.init(
            agentsCanEdit: settings.agentsCanEdit, agentActionsAutoApproved: settings.agentActionsAutoApproved,
            workspace: settings.workspace, projectsFolder: settings.projectsFolder,
            strategyGateSkipped: settings.gateMode(.strategy) == .skip,
            trustsPluginsAutomatically: settings.trustPluginsAutomatically)
    }

    /// The app's settings as its defaults hold them, for a headless host; the defaults are only read. Without the
    /// app's domain (never launched), the app's own defaults apply.
    @MainActor public static func appDefaults(_ defaults: UserDefaults? = UserDefaults(suiteName: appDefaultsDomain)) -> Self {
        // `SettingsModel.init` only reads; nothing below assigns to it, so nothing is written back.
        Self(SettingsModel(defaults: defaults ?? UserDefaults(suiteName: appDefaultsDomain) ?? .standard))
    }

    /// These settings with a command-line restriction applied: a flag can turn a permission off, never on.
    public func narrowed(noEdits: Bool = false, noAutoApprove: Bool = false) -> Self {
        var copy = self
        if noEdits { copy.agentsCanEdit = false }
        if noAutoApprove { copy.agentActionsAutoApproved = false }
        return copy
    }
}
