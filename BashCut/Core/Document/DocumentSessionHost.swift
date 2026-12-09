import BashCutAutomation
import BashCutEngine
import BashCutPlugin
import BashCutPlugins
import BashCutProject
import BashCutServices
import BashCutSession
import BashCutStorage
import Foundation

/// The app as its session's host (spec 15 §2.2): the scope guard, the busy editor and the first clip's canvas before
/// an edit; the agent diff, verdicts, preview, plugin events and the debug log after it; the approval sheet.
extension ProjectDocument: SessionHost {
    /// What `prepareEdit`/`prepareStep` decided, for `sessionDidCommit`.
    private struct EditContext {
        var scope: AgentScopeDecision
        var canvas: ProjectSetup.Canvas?
    }

    /// Written into the lock file the app holds.
    static var lockHolder: ProjectLockHolder { ProjectLockHolder(host: .app) }

    var kind: SessionHostKind { .app }
    var sessionSettings: SessionSettings { SessionSettings(settings) }
    var capabilities: CapabilityService? { plugins.service }
    var viewState: SessionViewState? {
        SessionViewState(playhead: playhead, selection: selectedID, selectedItems: selectedIDs, selectedTrack: selectedTrackID)
    }
    var pluginLibrary: (items: [LibraryItem], roots: [String: URL]) { (plugins.library.items, plugins.library.roots) }

    func select(_ ids: [String], track: String?) {
        select(ids)
        if let track { selectedTrackID = track }
    }

    func libraryDidChange() { libraryRevision += 1 }

    func projectFontAdded(root: URL) {
        ProjectFontCatalog.shared.activate(projectRoot: root)
        rebuild()
    }

    func runningCapability<T>(_ capability: String, _ body: () async throws -> T) async throws -> T {
        try await plugins.running(capability, body)
    }

    func isCapabilityBusy(_ capability: String) -> Bool { plugins.calling.contains(capability) }

    func capabilityJobStarted(
        _ job: String, method: String, author: Author, arguments: CommandArguments?,
        retry: @escaping @MainActor () async throws -> String?
    ) {
        trackPlaceholder(job, method: method, arguments: arguments, retry: retry)
    }

    func pluginEvent(_ event: PluginEvent, _ payload: [String: JSONValue]) { emitPluginEvent(event, payload) }

    func importedMediaProxies(_ mediaIDs: [String], author: Author) async -> [JSONValue] {
        do { return try await requestProxies(mediaIDs: mediaIDs, author: author) } catch {
            DebugLog.error(.storage, "proxy not queued", error: error)
            return []
        }
    }

    func prepareEdit(_ edit: SessionEdit) throws -> PreparedEdit {
        let scope = try checkAgentScope(
            edit.operation, label: edit.label, author: edit.author, baseRevision: edit.baseRevision,
            coalescingKey: edit.coalescingKey)
        let (operation, canvas) = edit.withFirstClipCanvas()
        try ensureEditable(author: edit.author)
        return PreparedEdit(operation, context: EditContext(scope: scope, canvas: canvas))
    }

    func prepareStep(undo: Bool, author: Author) throws -> Any? {
        try ensureEditable(author: author)
        let scope = try checkAgentScopeStep(undo: undo, author: author)
        if undo { recordUndoVerdict(by: author, before: project) }
        return EditContext(scope: scope, canvas: nil)
    }

    func sessionDidCommit(_ commit: SessionCommit) {
        let before = commit.before, author = commit.author
        if author.isAgent {
            markAgentChanges(from: before, author: author, label: commit.label)
            message = author.rawValue.capitalized + ": " + commit.label
        } else {
            recordNextEditVerdict(by: author, label: commit.label, before: before)
            clearAgentChange()
        }
        rebuild(coalescing: commit.coalescing)
        let context = commit.context as? EditContext
        recordScopeEdit(context?.scope ?? AgentScopeDecision(), before: before)
        var payload = editEventPayload(label: commit.label, author: author, before: before)
        switch commit.kind {
        case .edit:
            if let canvas = context?.canvas { showCanvasMessage(canvas) }
            if let why = commit.note?.why, !why.isEmpty { payload["why"] = .string(why) }
            emitPluginEvent(.editCommitted, payload)
            let operation = commit.operation.map(ProjectSession.describe) ?? "edit"
            DebugLog.write(
                .edit, "edit by \(author) rev \(before.revision)→\(project.revision) op=\(operation)"
                    + (before.tracks.map(\.id) == project.tracks.map(\.id) ? "" : " layers: \(layoutSummary())"))
        case .undo, .redo:
            let undo = commit.kind == .undo
            emitPluginEvent(undo ? .editUndone : .editRedone, payload)
            DebugLog.write(.edit, "\(undo ? "undo" : "redo") by \(author) rev \(before.revision)→\(project.revision)")
        }
    }

    func approve(_ request: ApprovalRequest, action: @escaping @MainActor () throws -> Void) throws -> ApprovalOutcome {
        let queued = try queuePrivilegedApproval(
            method: request.method, author: request.author, arguments: request.arguments, action: action)
        if !queued.autoApproved { message = String(localized: "Waiting for approval: \(request.method)") }
        return ApprovalOutcome(id: queued.id, autoApproved: queued.autoApproved)
    }

    func notify(_ message: String) {
        self.message = message
    }

    func contextFields() async -> [String: JSONValue] {
        [
            "playhead": .integer(playhead), "selection": selectedID.map(JSONValue.string) ?? .null,
            "selectedItems": .array(selectedIDs.map(JSONValue.string)),
            "selectedTrack": selectedTrackID.map(JSONValue.string) ?? .null,
            "busy": .bool(busy), "knowledge": agents.knowledgeStore.summary().json, "scope": agentScopeJSON,
            "agentPermissions": agentPermissionsJSON, "workflow": workflowContext,
        ]
    }

    private func showCanvasMessage(_ canvas: ProjectSetup.Canvas) {
        let name = switch canvas {
        case .portrait: String(localized: "Portrait · 9:16")
        case .landscape: String(localized: "Landscape · 16:9")
        case .square: String(localized: "Square · 1:1")
        }
        message = String(format: String(localized: "Canvas set to %@ to match the first clip"), name)
    }

    /// The preview's build, waited for briefly; nil while the timeline has none.
    func previewBuild() async throws -> CompositionSnapshot? {
        for _ in 0..<500 where preview.currentBuild == nil { try await Task.sleep(for: .milliseconds(10)) }
        return preview.currentBuild
    }

    func textContrast(_ rows: [JSONValue]) async throws -> [JSONValue]? { try await measureContrast(rows, frame: nil) }

    func reviewWindow(frame: Int, span: Int, step: Int) async -> String? {
        let window = try? await reviewWindow(CommandArguments([
            "frame": .integer(frame), "span": .integer(span), "step": .integer(step),
        ]))
        return window?.object["path"]?.string
    }

    /// The source next to the edit at each framing (`frameGrid` in source mode).
    func reframePreview(item: String, frames: [Int]) async -> JSONValue? {
        guard let start = project.tracks.flatMap(\.items).first(where: { $0.id == item })?.at else { return nil }
        do {
            return try await frameGrid(frames.map { (frame: start + $0, item: item) }, mode: "source", width: 390, sourceItem: item)
        } catch {
            DebugLog.write(.review, "no reframe preview for \(item): \(error.localizedDescription)")
            return nil
        }
    }

    /// A contact sheet at every cut and title, copied in as `sheet-N.png`.
    func reviewSheets(to folder: URL) async -> [String] {
        guard let sheet = try? await timelineSheet(CommandArguments(["cuts": .bool(true), "text": .bool(true)])) else { return [] }
        var written: [String] = []
        for (index, entry) in (sheet.object["sheets"]?.array ?? []).enumerated() {
            guard let path = entry.object["path"]?.string else { continue }
            let name = "sheet-\(index + 1).png"
            try? FileManager.default.copyItem(at: URL(fileURLWithPath: path), to: folder.appendingPathComponent(name))
            written.append(name)
        }
        return written
    }

    /// The lock for a file the app just created or imported. Nobody else should hold it; if somebody does, or the
    /// volume cannot lock, the project still opens, unlocked, and the debug log says so.
    func lockForNewFile(_ url: URL) -> ProjectLock? {
        if let held = session.heldLock(for: url) { return held }
        do {
            let lock = try ProjectStorage.lock(url, holder: Self.lockHolder)
            if !lock.isEnforced { DebugLog.write(.project, "the file system does not lock; \(url.path) is not locked") }
            return lock
        } catch {
            DebugLog.write(.project, "could not lock \(url.path): \(error.localizedDescription)")
            return nil
        }
    }
}

// MARK: - A project another host has open

extension ProjectDocument {
    /// The project is open in a headless session (or another app): offer to open it once that session closes it
    /// (spec 15 §4). Waiting checks the lock every second and stops when another project is opened.
    func offerOpenWhenUnlocked(_ url: URL, locked: ProjectLockedError) {
        let holder = locked.holder
        var title = String(localized: "This project is open in another BashCut session")
        if let holder, holder.host == .headless {
            title = String(format: String(localized: "This project is open in a headless BashCut session (pid %d)"), Int(holder.pid))
        }
        let detail = holder?.state == .finishingExports ? String(localized: "It is finishing an export.") : nil
        let choice = ModalCenter.shared.alert(
            "project-locked", title: title, message: detail,
            buttons: [ModalOption("wait", String(localized: "Open when it finishes")), ModalOption("cancel", String(localized: "Cancel"))])
        guard choice == "wait" else { return }
        message = String(format: String(localized: "Waiting for %@ to close"), url.deletingLastPathComponent().lastPathComponent)
        waitingToOpen = url
        lockWait = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard case .free = ProjectLocks.probe(url) else { continue }
                self?.cancelLockWait()
                self?.openProject(at: url)
                return
            }
        }
    }

    /// Stops waiting for a locked project: Cancel in the Welcome screen, or another project opened.
    func cancelLockWait() {
        lockWait?.cancel()
        lockWait = nil
        waitingToOpen = nil
    }
}

/// The session's media reads under the names the document's other handlers use.
extension ProjectDocument {
    func analysisSource(_ mediaID: String) throws -> (root: URL, media: Media, url: URL) {
        try session.analysisSource(mediaID)
    }

    nonisolated static func sourceURL(_ media: Media, root: URL, workspace: URL?) -> URL? {
        ProjectSession.sourceURL(media, root: root, workspace: workspace)
    }

    func storedAnalysis(_ mediaID: String) throws -> (root: URL, record: MediaAnalysis?) {
        try session.storedAnalysis(mediaID)
    }

    func storedTranscript(_ mediaID: String) async throws -> SourceTranscript? {
        try await session.storedTranscript(mediaID)
    }

    func heardTranscripts(media: String?) async -> [String: SourceTranscript] {
        await session.heardTranscripts(media: media)
    }

    func mediaDescriptionCoverage(_ media: Media) -> JSONValue { session.mediaDescriptionCoverage(media) }

    func proxyState(_ media: Media) -> ProxyState { session.proxyState(media) }
}
