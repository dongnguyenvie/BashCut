import BashCutAutomation
import BashCutEngine
import BashCutPlugin
import BashCutPlugins
import BashCutProject
import BashCutServices
import Foundation

/// Which process hosts a `ProjectSession` (spec 15 §2.2).
public enum SessionHostKind: String, Sendable {
    case app, headless
}

/// What the editor shows, for handlers that read the playhead or selection. A headless host has none.
public struct SessionViewState: Sendable, Equatable {
    public var playhead: Int
    public var selection: String?
    public var selectedItems: [String]
    public var selectedTrack: String?

    public init(playhead: Int, selection: String?, selectedItems: [String], selectedTrack: String?) {
        self.playhead = playhead
        self.selection = selection
        self.selectedItems = selectedItems
        self.selectedTrack = selectedTrack
    }
}

/// An edit on its way into history, as the session hands it to its host before applying it.
public struct SessionEdit {
    public var operation: EditOperation
    public let label: String
    public let author: Author
    public let baseRevision: Int?
    public let coalescingKey: String?
    public let note: EditNote?
    /// The project the edit applies to.
    public let project: Project

    /// The first picture clip on an empty timeline sets the canvas shape (`canvas auto`), in the same undo step as the
    /// clip; the shape it set, or nil. Agents outside the app (`external`) never change the canvas this way.
    public func withFirstClipCanvas() -> (EditOperation, ProjectSetup.Canvas?) {
        guard author != .external, project.canvasFromFirstClip, !project.hasPictureClip,
            let next = try? project.applying(operation).project,
            let format = project.formatForFirstClip(in: next)
        else { return (operation, nil) }
        DebugLog.write(.edit, "first clip sets the canvas to \(format.canvas.rawValue) \(format.width)x\(format.height)")
        let ops: [EditOperation] = [operation, .setFormat(width: format.width, height: format.height)]
        return (.group(label: label, author: author, ops: ops), format.canvas)
    }
}

/// What the host made of an edit: the operation to apply (the app may group it with a canvas change) and whatever
/// the host needs back once it landed (the app's scope decision).
public struct PreparedEdit {
    public var operation: EditOperation
    public var context: Any?

    public init(_ operation: EditOperation, context: Any? = nil) {
        self.operation = operation
        self.context = context
    }
}

/// A change that entered history.
public struct SessionCommit {
    public enum Kind: Sendable { case edit, undo, redo }

    public let kind: Kind
    public let label: String
    public let author: Author
    public let before: Project
    /// The applied operation, for `.edit`.
    public let operation: EditOperation?
    public let coalescing: Bool
    public let note: EditNote?
    /// `PreparedEdit.context`, or what `prepareStep` returned.
    public let context: Any?
}

/// A privileged command waiting for approval (spec 15 §5).
public struct ApprovalRequest: Sendable {
    public let method: String
    public let author: Author
    /// Shown to the user in the app's approval sheet; values longer than 1000 characters are cut there.
    public let arguments: [String: String]
    /// The files the action writes, which a headless policy confines to its output folders.
    public let outputs: [URL]
    /// Whether the action replaces earlier files (`export.start --overwrite`).
    public let overwrites: Bool

    public init(method: String, author: Author, arguments: [String: String], outputs: [URL] = [], overwrites: Bool = false) {
        self.method = method
        self.author = author
        self.arguments = arguments
        self.outputs = outputs
        self.overwrites = overwrites
    }
}

/// How a privileged request was answered: run at once (`autoApproved`, with the policy that allowed it) or waiting
/// for the user in the app.
public struct ApprovalOutcome: Sendable {
    public let id: UUID
    public let autoApproved: Bool
    /// `app-settings`, `flag` or `project` when a headless policy approved it; nil in the app.
    public let policy: String?

    public init(id: UUID = UUID(), autoApproved: Bool, policy: String? = nil) {
        self.id = id
        self.autoApproved = autoApproved
        self.policy = policy
    }

    public func json(output: URL) -> JSONValue {
        var fields: [String: JSONValue] = [
            "approval": .string(autoApproved ? "approved" : "pending"), "requestId": .string(id.uuidString),
            "output": .string(output.path),
        ]
        fields["policy"] = policy.map(JSONValue.string)
        return .object(fields)
    }
}

/// What differs between the app and a headless host, asked by the session and its command handlers instead of a
/// window (spec 15 §2.2).
@MainActor public protocol SessionHost: AnyObject {
    var kind: SessionHostKind { get }
    /// The agent switches and default folders: both hosts read the app's defaults.
    var sessionSettings: SessionSettings { get }
    /// Capability providers: the app's plugin manager, or the app's plugin folders and trust store headless.
    var capabilities: CapabilityService? { get }
    /// Playhead and selection; nil headless.
    var viewState: SessionViewState? { get }
    /// Library items of the plugins that may run now (#81) and their folders; none headless.
    var pluginLibrary: (items: [LibraryItem], roots: [String: URL]) { get }
    /// Selects `ids` (the last primary) and `track` in the view after an edit placed them; nothing headless.
    func select(_ ids: [String], track: String?)
    /// A library use was counted: the app refreshes its Recent list.
    func libraryDidChange()
    /// A text preset brought its font into the project at `root`: the app activates it and rebuilds the preview.
    func projectFontAdded(root: URL)
    /// Runs one call of `capability`, refusing a second call of it while one runs (the app shows it running).
    func runningCapability<T>(_ capability: String, _ body: () async throws -> T) async throws -> T
    /// Whether a call of `capability` runs now, so a capability job waits its turn.
    func isCapabilityBusy(_ capability: String) -> Bool
    /// A capability job started: the app shows a placeholder where its result lands and runs `retry` from it.
    func capabilityJobStarted(
        _ job: String, method: String, author: Author, arguments: CommandArguments?,
        retry: @escaping @MainActor () async throws -> String?)
    /// Tells subscribed plugins about `event` (#140); nothing headless, where plugin hooks do not run.
    func pluginEvent(_ event: PluginEvent, _ payload: [String: JSONValue])
    /// Checks an edit before it is applied (scope guard, busy editor, agent edit switch) and may change it.
    func prepareEdit(_ edit: SessionEdit) throws -> PreparedEdit
    /// Refuses an agent's edit or dry run while the host is busy (the app mid-gesture or in a long operation).
    func ensureEditable(author: Author) throws
    /// Where a dry-run edit would leave the agent's attached scope, for `outsideScope`; nil headless (no scope).
    func agentScopePreview(_ operation: EditOperation, author: Author) -> JSONValue?
    /// Checks an undo or redo before it runs; the result comes back in `SessionCommit.context`.
    func prepareStep(undo: Bool, author: Author) throws -> Any?
    /// Runs after a change entered history: the app rebuilds the preview, marks agent changes and tells plugins.
    func sessionDidCommit(_ commit: SessionCommit)
    /// Shows a privileged request for approval, or runs `action` at once when a setting or policy allows it.
    func approve(_ request: ApprovalRequest, action: @escaping @MainActor () throws -> Void) throws -> ApprovalOutcome
    /// The status bar in the app; the debug log headless.
    func notify(_ message: String)
    /// `context.get` fields only the host knows: view state, busy editor, agent scope and permissions, knowledge and
    /// workflow. A headless host reports the view fields as null.
    func contextFields() async -> [String: JSONValue]
    /// The timeline as the preview built it, for `review.sync --rendered`; nil when the host has no preview (the
    /// session builds it then).
    func previewBuild() async throws -> CompositionSnapshot?
    /// Text contrast rows (`ReviewEdit.contrastRows`) measured against the picture behind them; nil when the host
    /// cannot render stills (the review then has no text contrast).
    func textContrast(_ rows: [JSONValue]) async throws -> [JSONValue]?
    /// The path of a still window around `frame`, the proof `review.verify` shows; nil without a still renderer.
    func reviewWindow(frame: Int, span: Int, step: Int) async -> String?
    /// `clip.reframe`'s preview: the source next to the edit at each item frame of `item`, as `{path, rows}`; nil
    /// without a still renderer.
    func reframePreview(item: String, frames: [Int]) async -> JSONValue?
    /// Contact sheets at every cut and title copied into a review packet folder; the names written.
    func reviewSheets(to folder: URL) async -> [String]
    /// Refuses an export the host cannot start now: the app while its preview rebuilds the cache or its build holds
    /// video this Mac cannot decode; `normalizeAudio` needs an `audio.loudness` provider.
    func checkExportable(normalizeAudio: Bool) throws
    /// The plugin export steps (#634) a final export of `presets` runs first; none headless.
    func exportSteps(for presets: [ExportPreset]) -> [ExportStepRun]
    /// Runs `steps` as one job, then `export` on the project they left; returns the job ID.
    func startExportSteps(
        _ steps: [ExportStepRun], name: String, author: Author,
        then export: @escaping @MainActor @Sendable () throws -> JSONValue
    ) throws -> String
    /// An export entered the queue (`queued` behind a running one): the app's status bar, toast and plugin event.
    func exportQueued(_ request: ExportRequest, job: String, queued: Bool, author: Author)
    /// An export ended, after the session recorded a finished one: the app's toast, report sheet and plugin events.
    func exportFinished(_ request: ExportRequest, result: Result<ExportOutcome, any Error>, author: Author)
    /// Queues preview proxies for media an import just added and returns one status per media (`converting` when
    /// this Mac cannot decode it); none headless, where nothing is previewed.
    func importedMediaProxies(_ mediaIDs: [String], author: Author) async -> [JSONValue]
    /// A command saved the project (`export.start --wait --save`).
    func sessionDidSave(_ url: URL, revision: Int)
}
