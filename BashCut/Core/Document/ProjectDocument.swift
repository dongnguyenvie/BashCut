import AppKit
import BashCutAutomation
import BashCutEngine
import BashCutImport
import BashCutProject
import BashCutServices
import BashCutSession
import BashCutStorage
import Observation
import UniformTypeIdentifiers

@MainActor @Observable
final class ProjectDocument {
    /// The open project: history and commits, save state, the session lock, jobs, exports and review state (spec 15).
    /// The document adds the window; the properties below forward to it.
    let session: ProjectSession
    /// Polls a locked project's lock until its other host closes it, then opens it (`offerOpenWhenUnlocked`).
    @ObservationIgnored var lockWait: Task<Void, Never>?
    /// The project `lockWait` waits for, shown in the Welcome screen.
    var waitingToOpen: URL?
    /// Mutated only through `commit`, `commitUndo`/`commitRedo` and `replaceHistory` below.
    var history: ProjectHistory { session.history }
    /// The primary selected item: the one last clicked, which single-item actions and the Inspector use. Setting it
    /// selects that item alone; `select(_:primary:)` selects several.
    var selectedID: String? {
        didSet {
            guard !settingSelection else { return }
            let previous = selectedIDs
            selectedIDs = selectedID.map { [$0] } ?? []
            if selectedID != oldValue || selectedIDs != previous { selectionDidChange() }
        }
    }
    /// Every selected item, in the order they were selected; contains `selectedID`. Set it through `select(_:primary:)`.
    var selectedIDs: [String] = []
    @ObservationIgnored var settingSelection = false
    @ObservationIgnored var clipboard: TimelineClipboard? // Clips copied or cut here (the OS pasteboard has them too).
    var selectedTrackID: String? {
        didSet { if selectedTrackID != oldValue { selectionDidChange() } }
    }
    var message = ""
    /// Bumped when library items are saved or removed, so the library panels read them again.
    var libraryRevision = 0
    var busy = false
    var dirty: Bool {
        get { session.dirty }
        set { session.dirty = newValue }
    }
    var creatingProject = false
    var privilegedApproval: PrivilegedApprovalPrompt?
    /// An agent edit outside its attached scope, waiting for the user (#356).
    var scopeHold: AgentScopeHold?
    /// The workflow gate waiting for the user (P1-D5), and this session's checkpoints.
    var checkpoint: CheckpointRequest?
    var checkpoints: [CheckpointRequest] = []
    var fileURL: URL? { session.fileURL }
    /// Skill reads made before any project was open, written to the run log of the next project that opens.
    var pendingRunEntries: [[String: JSONValue]] = []
    /// Skill reads of the last half hour, so a project created or opened right after has them in its run log.
    var recentSkillReads: [(date: Date, entry: [String: JSONValue])] = []
    /// The last job waiting for or running each capability, so a second request queues behind it (#507).
    var capabilityTurns: [String: Task<Void, Never>] = [:]
    let sourceViewer = SourceViewerModel()
    let waveforms = WaveformModel()
    /// Saves, autosaves and the disk watch for the open file.
    var fileSync: FileSyncController { session.fileSync }
    /// Report of the timeline import that created the open project.
    var importReport: TimelineImport?
    var reviewLoudness: ReviewLoudness? {
        get { session.reviewLoudness }
        set { session.reviewLoudness = newValue }
    }
    var lastRender: (url: URL, revision: Int)? {
        get { session.lastRender }
        set { session.lastRender = newValue }
    }
    let voiceClone = VoiceCloneDraft() // The Voice panel's Clone a voice sheet (#532).
    var reviewPicture: ReviewPicture? {
        get { session.reviewPicture }
        set { session.reviewPicture = newValue }
    }
    var reviewPluginIssues: ReviewPluginIssues? {
        get { session.reviewPluginIssues }
        set { session.reviewPluginIssues = newValue }
    }
    var reviewTranscripts: [String: SourceTranscript] {
        get { session.reviewTranscripts }
        set { session.reviewTranscripts = newValue }
    }
    var reviewRounds: [(revision: Int, issues: [ReviewIssue], project: Project)] {
        get { session.reviewRounds }
        set { session.reviewRounds = newValue }
    }
    var deliveredQC: [DeliveredFacts] {
        get { session.deliveredQC }
        set { session.deliveredQC = newValue }
    }
    var sessionID = UUID()
    /// Socket server, command registry and the external-agent token file.
    let automation: AutomationController
    var agentChangedIDs = Set<String>()
    var agentChange: AgentChangeRecord?
    let doctor = DoctorModel()
    let appUpdate = AppUpdateModel.shared
    /// A timeline drag is in progress; only guards autosave and agent edits, so views do not observe it.
    @ObservationIgnored var timelineGestureActive = false
    let settings: SettingsModel // Preferences and recent projects.
    let ui: EditorUIState // Zoom, toggles, panels and open sheets.
    let fullScreenPreview = FullScreenPreview() // The full-screen preview window (#530).
    @ObservationIgnored lazy var agents = AgentDockModel(document: self)
    @ObservationIgnored lazy var chatAgents = ChatAgents(document: self)
    @ObservationIgnored lazy var runPanel = RunPanelModel(document: self) // The run panel and result card (#447, #448).
    @ObservationIgnored lazy var activity = AgentActivityModel(document: self) // What agents are doing (#534).
    @ObservationIgnored lazy var plugins = PluginManagerModel(settings: { [unowned self] in settings })
    @ObservationIgnored lazy var pluginViews = PluginViews(document: self)
    @ObservationIgnored lazy var batchWindow = BatchWindowModel(document: self) // The batch runner window (P2-C2).
    @ObservationIgnored lazy var pluginHooks = PluginHookDispatcher(document: self)
    /// The plugin whose proposal is being committed, so its own hooks do not hear about it.
    @ObservationIgnored var pluginEditSource: String?
    @ObservationIgnored var privilegedAction: (@MainActor () throws -> Void)?
    let engine: any RenderEngine
    /// Program and comparison players, the playhead and the composition they play.
    let preview: PreviewController
    var jobs: JobCenter { session.jobs }
    var exports: ExportController { session.exports }
    /// Preview proxies for heavy footage, made one at a time; the preview rebuilds as each one lands.
    var proxies: ProxyQueue { session.proxies }

    /// App-wide services come from `services`; per-project controllers are created here.
    init(services: AppServices) {
        engine = services.engine
        settings = services.settings
        automation = services.automation
        preview = PreviewController(engine: services.engine)
        session = ProjectSession(engine: services.engine, registry: services.automation.registry)
        ui = EditorUIState(settings: services.settings)
        preview.onMessage = { [weak self] in self?.message = $0 }
        preview.onPlaybackStopped = { [weak self] frame in
            self?.emitPluginEvent(.playbackStopped, ["playhead": .integer(frame)])
        }
        session.host = self
        session.onProxyFinished = { [weak self] _ in self?.rebuild() }
        // The result card counted the issues before the delivered file was measured (black or silent stretches).
        session.onDeliveredQC = { [weak self] in self?.runPanel.refresh(force: true) }
        jobs.onFinished = { [weak self] job in
            guard job.method != "plugins.run" || job.state != .completed else { return }
            self?.emitPluginEvent(.jobFinished, job.json.object)
        }
    }

    var project: Project { history.project }
    var registry: CommandRegistry { automation.registry }
    var playhead: Int { preview.playhead }
    var selected: Item? { project.tracks.flatMap(\.items).first { $0.id == selectedID } }
    var selectedItemTrack: Track? {
        guard let selectedID else { return nil }
        return project.tracks.first { $0.items.contains(where: { $0.id == selectedID }) }
    }

    func confirmDiscard(removeRecovery: Bool = true) -> Bool {
        guard dirty else { return true }
        let choice = ModalCenter.shared.alert(
            "discard-changes", title: String(localized: "Discard unsaved changes?"),
            buttons: [ModalOption("cancel", String(localized: "Cancel")), ModalOption("discard", String(localized: "Discard"))])
        guard choice == "discard" else { return false }
        if removeRecovery, let fileURL {
            Task {
                do { try await storage.discardRecovery(at: fileURL) } catch {
                    message = error.localizedDescription
                }
            }
        }
        return true
    }

    /// Close Project (⇧⌘W): saves unsaved changes, like the autosave would, then shows the Welcome screen. A failed
    /// save (such as a disk conflict) keeps the project open.
    func closeProject() {
        guard fileURL != nil, !busy, !saving else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                if dirty { try await saveNow() }
                closeToWelcome()
            } catch is StorageError {
                message = String(localized: "The project changed on disk; resolve it before closing")
            } catch {
                message = error.localizedDescription
            }
        }
    }

    /// The project is saved or its changes are dropped: forget it and show the Welcome screen.
    func closeToWelcome() {
        guard let closed = fileURL else { return }
        DebugLog.write(.project, "closed \(closed.path)")
        reset(Project(name: "Untitled"), url: nil)
        message = String(localized: "Project closed")
    }

    func newProject() {
        guard !busy, !saving else { return }
        ui.showNewProject = true
    }

    func openProject() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.directoryURL = settings.recentProjects.first?.deletingLastPathComponent()
        guard let url = ModalCenter.shared.open(panel, name: "open-project")?.first else { return }
        openProject(at: url)
    }

    func openProject(at url: URL) {
        guard !busy, !saving, confirmDiscard() else { return }
        cancelLockWait()
        guard FileManager.default.fileExists(atPath: url.path) else {
            settings.forgetRecentProject(url)
            message = String(localized: "The project file is no longer available")
            return
        }
        busy = true
        Task {
            defer { busy = false }
            do {
                try await loadProject(at: url, offerRecovery: true)
            } catch let locked as ProjectLockedError {
                DebugLog.write(.project, "open refused: \(locked.localizedDescription)")
                offerOpenWhenUnlocked(url, locked: locked)
            } catch {
                DebugLog.error(.project, "open failed", error: error, detail: url.path)
                message = error.localizedDescription
            }
        }
    }

    /// Loads and shows a project. With `offerRecovery`, asks whether to restore autosaved edits; automation
    /// keeps the saved project and leaves the recovery file for the next interactive open.
    func loadProject(at url: URL, offerRecovery: Bool) async throws {
        let lock = try session.heldLock(for: url) ?? ProjectStorage.lock(url, holder: Self.lockHolder)
        let loaded: ProjectLoad
        do { loaded = try await storage.load(url) } catch {
            if lock !== session.lock { lock.release() }
            throw error
        }
        let movedCaches = ProjectCache.prepare(projectRoot: url.deletingLastPathComponent())
        if !movedCaches.isEmpty {
            DebugLog.write(.project, "moved caches into .bashcut/cache: \(movedCaches.joined(separator: ", "))")
        }
        reset(loaded.history.project, url: url, lock: lock)
        replaceHistory(loaded.history)
        fileSync.accept(loaded.diskData)
        logOpened(url, data: loaded.diskData)
        message = loaded.warning ?? ""
        if let warning = loaded.warning { DebugLog.write(.project, "warning: \(warning)") }
        if offerRecovery, let recovery = loaded.recovery {
            let choice = ModalCenter.shared.alert(
                "recover-edits", title: String(localized: "Recover unsaved edits?"),
                buttons: [ModalOption("recover", String(localized: "Recover")),
                          ModalOption("use-saved", String(localized: "Use saved project"))])
            if choice == "recover" {
                replaceHistory(recovery)
                dirty = true
            } else {
                try await storage.discardRecovery(at: url)
            }
        }
        restoreLatestAgentChangeFromHistory()
        relinkOlderMediaPaths(projectRoot: url.deletingLastPathComponent())
        copyProjectLooksToLibrary()
        rebuild()
        emitPluginEvent(.projectOpened, [
            "path": .string(url.path), "name": .string(project.name), "rev": .integer(project.revision),
        ])
    }

    /// Projects saved before footage paths went through the `footage` link store `../../…` paths;
    /// rewrite them as one undoable edit so the project survives a move.
    private func relinkOlderMediaPaths(projectRoot: URL) {
        guard let relinked = MediaPathResolver.relinkingMedia(in: project, projectRoot: projectRoot) else { return }
        do {
            try commit(.restore(relinked), label: "Relink media paths", author: .user)
            message = String(localized: "Media paths now go through the footage link; save to keep them")
            DebugLog.write(.project, "relinked media paths through project folder links")
        } catch {
            DebugLog.write(.project, "relink skipped: \(error.localizedDescription)")
        }
    }

    /// Shows `project` from `url`, or the Welcome screen with no project when `url` is nil (Close Project). `lock` is
    /// the session lock already taken on `url`; without one the lock is taken here (a project just created or
    /// imported), and the old project's lock is released.
    func reset(_ project: Project, url: URL?, lock: ProjectLock? = nil) {
        // Drop deliveries still waiting for the old project, then tell plugins it closed.
        pluginHooks.reset()
        if let previous = fileURL {
            emitPluginEvent(.projectClosed, ["path": .string(previous.path), "name": .string(self.project.name)])
        }
        plugins.proposals.removeAll()
        plugins.pendingAction = nil
        for pending in plugins.confirmations { resolvePluginConfirm(pending.id, run: false) }
        if privilegedApproval != nil { resolvePrivilegedApproval(false) }
        resolveScopeHold(.reject, byUser: false)
        resolveCheckpoint(.withdrawn)
        checkpoints.removeAll()
        // Terminals stay open; pending session lookups end with the old project.
        let liveBookmarks = agents.liveBookmarks()
        agents.resetProjectState()
        sourceViewer.reset()
        waveforms.reset()
        agentChangedIDs.removeAll()
        agentChange = nil
        sessionID = UUID()
        importReport = nil
        ui.closeProjectSheets()
        privilegedApproval = nil
        privilegedAction = nil
        let previousURL = fileURL
        session.reset(project, url: url, lock: lock ?? url.flatMap(lockForNewFile))
        clearAgentChange()
        preview.reset(project)
        if url != nil, url != previousURL { flushPendingRunEntries() }
        resetReviewMeasurements()
        ProjectFontCatalog.shared.activate(projectRoot: url?.deletingLastPathComponent())
        if let url { settings.rememberRecentProject(url, name: project.name) }
        selectedID = nil
        selectedTrackID = nil
        timelineGestureActive = false
        dirty = false
        message = ""
        startExternalFileMonitor()
        agents.projectChanged()
        chatAgents.projectChanged()
        pluginViews.reset()
        registry.projectSwitched(to: url == nil ? "no project" : project.name)
        agents.keepSessions(after: liveBookmarks)
        plugins.refresh(projectRoot: url?.deletingLastPathComponent())
        // The new project gets the plugin skills linked even when the list did not change.
        syncPluginSkillLinks()
        if settings.checkPluginUpdatesDaily { Task { await plugins.checkForUpdatesIfDue() } }
        if settings.checkAppUpdatesDaily { checkAppUpdateIfDue() }
    }

    func addCaption() {
        var item = Item(at: playhead, duration: max(1, min(90, project.duration - playhead)))
        item["text"] = .string("Món ngon ở Buôn Ma Thuột")
        item["textPreset"] = .string("bold-outline")
        do {
            try commit(.insert(track: project.requireTrack(role: TrackRole.captions).id, item: item), label: "Add caption")
        } catch { message = error.localizedDescription }
        selectedID = item.id
    }
    func split(author: Author = .user) throws {
        guard let selectedID else { throw ProjectError.invalid("Select a clip to split") }
        try commit(.split(item: selectedID, atFrame: playhead, newID: UUID().uuidString), label: "Split", author: author)
    }
    func delete(ripple: Bool = true, author: Author = .user) throws {
        guard let selectedID else { throw ProjectError.invalid("Select a clip to delete") }
        if selectedIDs.count > 1 {
            try commitSelection(
                SelectionEdits.delete(selectedIDs, ripple: ripple, in: project),
                label: ripple ? "Ripple delete clips" : "Lift clips", author: author)
        } else {
            try commit(.delete(item: selectedID, ripple: ripple), label: ripple ? "Ripple delete" : "Lift clip", author: author)
        }
        self.selectedID = nil
    }
    func rebuild(coalescing: Bool = false) {
        let root = fileURL?.deletingLastPathComponent()
        if let root { waveforms.update(media: project.media, root: root) }
        preview.rebuild(project, root: root, workspace: settings.workspace, coalescing: coalescing)
    }
}

// MARK: - Edit choke point

extension ProjectDocument {
    /// The only way an edit enters history. It enforces conflict, busy and revision rules, records or
    /// clears the agent diff, marks the document dirty and rebuilds the preview.
    @discardableResult
    func commit(
        _ operation: EditOperation, label: String, author: Author = .user, baseRevision: Int? = nil,
        coalescingKey: String? = nil
    ) throws -> Int {
        try commitEdit(
            operation, label: label, author: author, baseRevision: baseRevision, coalescingKey: coalescingKey
        ).revision
    }

    /// `commit`, also reporting whether the edit changed anything. An edit that changes nothing keeps the
    /// revision, adds no undo step, leaves the agent diff alone and emits no plugin event. `note` (why and evidence)
    /// stays with the undo step. The session applies it; `prepareEdit` and `sessionDidCommit` add the editor's part.
    func commitEdit(
        _ operation: EditOperation, label: String, author: Author = .user, baseRevision: Int? = nil,
        coalescingKey: String? = nil, note: EditNote? = nil
    ) throws -> (revision: Int, changed: Bool) {
        try session.commitEdit(
            operation, label: label, author: author, baseRevision: baseRevision, coalescingKey: coalescingKey, note: note)
    }

    /// The first picture clip on an empty timeline sets the canvas shape, in the same undo step as the clip.
    func withFirstClipCanvas(
        _ operation: EditOperation, label: String, author: Author
    ) -> (EditOperation, ProjectSetup.Canvas?) {
        guard author != .external, project.canvasFromFirstClip, !project.hasPictureClip,
            let next = try? project.applying(operation).project,
            let format = project.formatForFirstClip(in: next)
        else { return (operation, nil) }
        DebugLog.write(.edit, "first clip sets the canvas to \(format.canvas.rawValue) \(format.width)x\(format.height)")
        let ops: [EditOperation] = [operation, .setFormat(width: format.width, height: format.height)]
        return (.group(label: label, author: author, ops: ops), format.canvas)
    }

    func dryRunEdit(_ operation: EditOperation, author: Author, baseRevision: Int) throws -> JSONValue {
        try ensureEditable(author: author)
        return try session.dryRunEdit(operation, baseRevision: baseRevision)
    }

    @discardableResult
    func commitUndo(author: Author = .user, baseRevision: Int? = nil) throws -> Int {
        try session.commitUndo(author: author, baseRevision: baseRevision)
    }

    @discardableResult
    func commitRedo(author: Author = .user, baseRevision: Int? = nil) throws -> Int {
        try session.commitRedo(author: author, baseRevision: baseRevision)
    }

    /// Replaces history wholesale when a project is opened, recovered or imported.
    func replaceHistory(_ replacement: ProjectHistory) {
        session.replaceHistory(replacement)
        clearAgentChange()
    }

    /// UI convenience: reports failures in the status bar instead of throwing.
    func apply(_ operation: EditOperation, label: String) {
        // Failures are logged by `commit`.
        do { try commit(operation, label: label) } catch { message = error.localizedDescription }
    }

    func undo() { run(.undo) }
    func redo() { run(.redo) }

    func ensureEditable(author: Author) throws {
        try session.ensureNoConflict(author: author)
        if author.isAgent, busy || timelineGestureActive {
            throw AutomationBusy()
        }
    }
}

/// Thrown when an agent edit arrives while the user is mid-gesture or a long operation runs.
struct AutomationBusy: LocalizedError, RPCFailureProviding {
    var errorDescription: String? { rpcFailure.message }
    var rpcFailure: RPCFailure { RPCFailure(-32003, "The editor is busy or has a file conflict; retry later", category: .busyRunning) }
}
