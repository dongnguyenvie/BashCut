import BashCutAutomation
import BashCutEngine
import BashCutProject
import BashCutServices
import BashCutStorage
import Foundation

extension ProjectDocument {
    typealias CommandBody = @MainActor (ProjectDocument, CommandArguments, Author?) async throws -> JSONValue
    typealias AuthoredCommandBody = @MainActor (ProjectDocument, CommandArguments, Author) async throws -> JSONValue

    func startAutomation() {
        registry.currentRevision = { [weak self] in self?.project.revision }
        registry.resolveTrack = { [weak self] in self?.project.resolveTrackReference($0) ?? $0 }
        registry.onActivity = { [weak self] in self?.activity.record($0) }
        session.registerCommands(on: registry)
        registerProjectCommands()
        registerCaptionCommands()
        registerCapabilityCommands()
        registerDialogCommands()
        registerDialogs()
        registerImportCommands()
        registerProxyCommands()
        registerMediaAnalysisCommands()
        registerSourceTranscriptCommands()
        registerMediaDescriptionCommands()
        registerMediaStillsCommands()
        registerReviewTimingCommands()
        registerTimelineStillsCommands()
        registerColorMeasureCommands()
        registerBeatGridCommands()
        registerVisionCommands()
        registerImageCommands()
        registerPictureCommands()
        registerSpeechRateCommands()
        registerVoiceCheckCommands()
        registerVoiceTakeCommands()
        registerVoiceCloneCommands()
        registerVoiceLineCommands()
        registerPlanCommands()
        registerWorkflowCommands()
        registerSelectsCommands()
        registerPlanCutCommands()
        registerVariantCommands()
        registerBatchCommands()
        registerPackagingCommands()
        registerLedgerCommands()
        registerStorageCommands()
        registerLibraryCommands()
        registerAgentKitCommands()
        registerAppCommands()
        registerChatAgentCommands()
        registerChatScopeCommands()
        registerFollowUpCommands()
        registerTerminalCommands()
        registerUICommands()
        registerUIActionCommands()
        registerToolCommands()
        registerPluginCommands()
        registerPluginViewCommands()
        plugins.jobs = jobs
        plugins.onSkillsChanged = { [weak self] in self?.pluginSkillsChanged() }
        plugins.service.optionValues = { [weak self] plugin in
            await MainActor.run { self?.pluginOptionValues(plugin, revealSecrets: true) ?? [:] }
        }
        plugins.refresh(projectRoot: nil)
        emitPluginEvent(.appLaunched)
        // At launch, also with no project open: a new release opens Software Update once.
        if settings.checkAppUpdatesDaily { checkAppUpdateIfDue() }
        assert(registry.unhandledCommands.isEmpty, "Unhandled commands: \(registry.unhandledCommands)")
        Task { _ = await agentConfigFolders() }
        Task {
            do {
                try await automation.start()
                applyExternalAgentAccess(enabled: settings.allowExternalAgents)
            } catch { message = error.localizedDescription }
        }
    }

    /// Registers a handler that holds the document weakly. Arguments are already validated against the spec.
    func handle(_ method: String, _ body: @escaping CommandBody) {
        registry.register(method) { [weak self] arguments, author in
            guard let self else { throw RPCFailure(-32000, "Editor closed") }
            return try await body(self, arguments, author)
        }
    }

    /// Edit and privileged commands: the registry has already rejected requests without a session token. A result
    /// object of a command that changed the project carries `changes`, a bounded digest of what changed (P2-G1).
    func handleAuthored(_ method: String, _ body: @escaping AuthoredCommandBody) {
        handle(method) { document, arguments, author in
            guard let author else { throw RPCFailure(-32001, "A live agent session token is required") }
            let before = document.project
            let result = try await body(document, arguments, author)
            guard case .object(var fields) = result, fields["changes"] == nil,
                document.project.revision != before.revision, document.project["id"] == before["id"]
            else { return result }
            fields["changes"] = ChangeDigest.json(before: before, after: document.project)
            if fields["rev"] == nil { fields["rev"] = .integer(document.project.revision) }
            return .object(fields)
        }
    }

    private func registerUICommands() {
        handle("ui.select") { document, arguments, _ in
            var ids = arguments.optionalString("item").map { [$0] } ?? []
            ids += (arguments.optionalString("items") ?? "").split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            let existing = Set(document.project.tracks.flatMap(\.items).map(\.id))
            if let unknown = ids.first(where: { !existing.contains($0) }) {
                throw RPCFailure(-32602, "Unknown item \(unknown)")
            }
            if arguments.bool("add") { ids = document.selectedIDs + ids }
            if let track = arguments.optionalString("track") {
                guard document.project.tracks.contains(where: { $0.id == track }) else {
                    throw RPCFailure(-32602, "Unknown layer \(track)")
                }
                document.selectedTrackID = track
                if !ids.isEmpty { document.select(ids) }
            } else {
                document.select(ids)
            }
            document.showTimelineViewer()
            return .bool(true)
        }
        handle("ui.seek") { document, arguments, _ in
            let frame = try arguments.int("frame")
            guard frame <= document.project.duration else {
                throw RPCFailure(-32602, "frame must be within the timeline")
            }
            document.showTimelineViewer()
            document.preview.seek(frame)
            return .bool(true)
        }
        handle("ui.frame") { document, arguments, _ in
            let frame = arguments.optionalInt("frame")
            if let frame, frame >= document.project.duration {
                throw RPCFailure(-32602, "frame must be within the timeline")
            }
            var maximum = 1_280
            if let width = arguments.bool("phone") ? 390 : arguments.optionalInt("width") {
                let project = document.project
                maximum = Int((Double(width) * Double(max(project.width, project.height)) / Double(max(1, project.width))).rounded())
            }
            let capture = try await document.captureAgentFrame(at: frame, maximumDimension: maximum)
            var path = capture.url.path
            if let out = arguments.optionalString("out") {
                // `--out` (#507-25b): the caller's own file, as well as the kept copy.
                let url = URL(fileURLWithPath: (out as NSString).expandingTildeInPath)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
                try FileManager.default.copyItem(at: capture.url, to: url)
                path = url.path
            }
            return capture.json(path: path)
        }
    }

    /// `a`, or `a (3 items: a, b, c)` when several are selected.
    private var selectionText: String {
        guard let selectedID else { return "none" }
        guard selectedIDs.count > 1 else { return selectedID }
        return "\(selectedID) (\(selectedIDs.count) items: \(selectedIDs.joined(separator: ", ")))"
    }

    func contextText() -> String {
        """
        [BashCut context]
        project: \(fileURL?.path ?? "none open yet (use project create or project open)")
        rev: \(project.revision)
        selection: \(selectionText)
        playhead: \(playhead) frames
        \(pluginActionsText())
        [/BashCut context]
        """
    }

    /// Installed plugin actions in one line each, for agent prompts: id, title, when, and parameters with their
    /// ranges and defaults.
    func pluginActionsText() -> String {
        guard !plugins.actions.isEmpty else { return "plugin actions: none installed (plugins search finds more)" }
        let lines = plugins.actions.map { action -> String in
            let params = action.params.map { option -> String in
                var text = "\(option.id) \(option.type.rawValue)"
                if let minimum = option.minimum, let maximum = option.maximum { text += " \(minimum)…\(maximum)" }
                if let value = option.defaultValue, let json = try? JSONEncoder().encode(value) {
                    text += " =" + (String(bytes: json, encoding: .utf8) ?? "")
                }
                return text
            }
            return "- \(action.id) (\(action.plugin.manifest.displayName)): \(action.title)"
                + (action.spec.when.map { "; when \($0)" } ?? "")
                + (params.isEmpty ? "" : "; params " + params.joined(separator: ", "))
        }
        return (["plugin actions (bashcut plugins run ID --params JSON):"] + lines).joined(separator: "\n")
    }
    func markAgentChanges(from before: Project, author: Author, label: String) {
        let changes = project.itemChanges(from: before)
        agentChange = AgentChangeRecord(
            author: author, label: label, beforeRevision: before.revision,
            afterRevision: project.revision, changes: changes, command: CommandCaller.method)
        agentChangedIDs = Set(changes.compactMap { $0.after == nil ? nil : $0.itemID })
        activity.flash(changes.compactMap { $0.after == nil ? nil : $0.itemID })
    }

    func clearAgentChange() {
        agentChange = nil
        agentChangedIDs.removeAll()
        ui.showAgentChanges = false
    }

    func restoreLatestAgentChangeFromHistory() {
        guard let entry = history.lastUndo, entry.author.isAgent, let before = entry.before
        else { return clearAgentChange() }
        markAgentChanges(from: before, author: entry.author, label: entry.label)
    }

    var canUndoAgentChange: Bool {
        guard let change = agentChange, change.afterRevision == project.revision,
            let entry = history.lastUndo
        else { return false }
        return entry.author == change.author && entry.label == change.label
    }

    func undoAgentChange() {
        guard canUndoAgentChange else { return }
        undo()
    }
}
