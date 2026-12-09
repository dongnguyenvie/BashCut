import BashCutAutomation
import BashCutEngine
import BashCutProject
import BashCutSession
import BashCutStorage
import Foundation

/// Project lifecycle shared by the UI and automation, plus the token file for agents outside the app.
extension ProjectDocument {
    /// Creates a project folder like the New Project wizard and shows it.
    func createProject(_ setup: ProjectSetup, in parent: URL, footage: URL? = nil) async throws -> URL {
        let previousURL = fileURL
        let created = try await ProjectSession.createProject(
            setup, in: parent, footage: footage, defaultFolder: settings.defaultProjectsFolder, storage: storage)
        if let previousURL { try? await storage.discardRecovery(at: previousURL) }
        reset(created.project, url: created.url)
        fileSync.accept(created.diskData)
        message = String(localized: "Project created")
        DebugLog.write(.project, "created \(created.url.path) layers: \(layoutSummary())")
        emitPluginEvent(.projectCreated, ["path": .string(created.url.path), "name": .string(created.project.name)])
        return created.url
    }

    /// Automation never shows the discard dialog: unsaved changes need an explicit save or discard.
    func leaveCurrentProject(_ arguments: CommandArguments) async throws {
        guard !busy, !saving else { throw AutomationBusy() }
        guard dirty else { return }
        if arguments.bool("saveCurrent") {
            try await saveNow()
        } else if arguments.bool("discardCurrent") {
            if let fileURL { try await storage.discardRecovery(at: fileURL) }
            DebugLog.write(.project, "discarded unsaved changes of \(fileURL?.path ?? "unsaved project")")
        } else {
            throw RPCFailure(
                -32602, "The open project \(fileURL?.deletingLastPathComponent().lastPathComponent ?? "") has unsaved "
                    + "changes; pass saveCurrent or discardCurrent (CLI --save-current or --discard-current)")
        }
    }

    /// The project's canvas from its size (square when equal sides).
    var canvas: ProjectSetup.Canvas {
        project.width == project.height ? .square : (project.width > project.height ? .landscape : .portrait)
    }

    /// Changes the canvas (toolbar format menu) as one undoable edit, keeping the short side unless given.
    @discardableResult
    func setCanvas(
        _ canvas: ProjectSetup.Canvas, shortSide: Int? = nil, author: Author = .user, baseRevision: Int? = nil
    ) throws -> Int {
        try session.setCanvas(canvas, shortSide: shortSide, author: author, baseRevision: baseRevision)
    }

    @discardableResult
    func setClipFill(_ fill: Bool, author: Author = .user, baseRevision: Int? = nil) throws -> Int {
        try session.setClipFill(fill, author: author, baseRevision: baseRevision)
    }

    @discardableResult
    func setOutputPresets(_ presets: [String], author: Author = .user, baseRevision: Int? = nil) throws -> Int {
        try session.setOutputPresets(presets, author: author, baseRevision: baseRevision)
    }

    func formatCommand(_ arguments: CommandArguments, author: Author) throws -> JSONValue {
        try session.formatCommand(arguments, author: author)
    }

    func projectResult() -> JSONValue {
        .object(["project": fileURL.map { .string($0.path) } ?? .null, "rev": .integer(project.revision)])
    }

    func registerProjectCommands() {
        handleAuthored("project.open") { document, arguments, _ in
            let path = try arguments.string("path")
            guard path.hasPrefix("/"), let url = ProjectStorage.projectFile(for: URL(fileURLWithPath: path)) else {
                throw RPCFailure(-32602, "No project at \(path)")
            }
            try await document.leaveCurrentProject(arguments)
            document.busy = true
            defer { document.busy = false }
            try await document.loadProject(at: url, offerRecovery: false)
            return document.projectResult()
        }
        handleAuthored("project.close") { document, arguments, _ in
            guard document.fileURL != nil else { throw RPCFailure(-32602, "No project is open") }
            try await document.leaveCurrentProject(arguments)
            document.closeToWelcome()
            return document.projectResult()
        }
        handleAuthored("project.create") { document, arguments, author in
            let (setup, parent, footage, file) = try ProjectSession.projectCreation(
                arguments, defaultFolder: document.settings.defaultProjectsFolder)
            let importing = arguments.bool("importFootage")
            if importing, footage == nil { throw RPCFailure(-32602, "import needs a footage folder") }
            let brand = try arguments.optionalString("brand").map { try document.libraryCatalog.item($0) }
            if let brand, brand.kind != .brand { throw RPCFailure(-32602, "\(brand.reference) is not a brand kit") }
            try await document.leaveCurrentProject(arguments)
            document.busy = true
            do {
                defer { document.busy = false }
                _ = try await document.createProject(setup, in: parent, footage: footage)
            }
            if let brand { try document.applyBrand(brand, author: author) }
            guard importing, let footage else { return document.projectResult() }
            return try await document.importCreatedFootage(footage, only: file.map { [$0] }, author: author)
        }
        handleAuthored("project.folder") { document, arguments, _ in
            let path = arguments.optionalString("path")
            if arguments.bool("reset") {
                guard path == nil else { throw RPCFailure(-32602, "Give a path or --reset, not both") }
                document.settings.projectsFolder = nil
            } else if let path {
                let url = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
                var isDirectory: ObjCBool = false
                guard url.path.hasPrefix("/"), FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
                    isDirectory.boolValue
                else { throw RPCFailure(-32602, "No folder at \(path)") }
                document.settings.rememberProjectsFolder(url)
            }
            return .object([
                "folder": .string(document.settings.defaultProjectsFolder.path),
                "standard": .bool(document.settings.projectsFolder == nil),
            ])
        }
        handleAuthored("project.save") { document, _, _ in
            try await document.saveNow()
            return document.projectResult()
        }
    }

    /// `project create --import`: the footage folder imported as media, then transcription and picture analysis
    /// started for every media, so the survey can begin while they run. A job that cannot start (no transcription
    /// plugin) is reported in its place; the project stays created either way.
    func importCreatedFootage(_ footage: URL, only: [URL]?, author: Author) async throws -> JSONValue {
        guard let root = fileURL?.deletingLastPathComponent() else { return projectResult() }
        let imported = try await importFolder(
            footage, root: root, arguments: CommandArguments(["baseRev": .integer(project.revision)]), author: author,
            only: only)
        var jobs: [String: JSONValue] = [:]
        do {
            jobs["transcribe"] = try await startMediaTranscribe(mediaID: nil, provider: nil, force: false, author: author)
                .object["job"] ?? .null
        } catch { jobs["transcribe"] = .object(["error": .string(error.localizedDescription)]) }
        do {
            jobs["analyze"] = try startMediaAnalyze(mediaID: nil, force: false, rate: nil, author: author).object["job"] ?? .null
        } catch { jobs["analyze"] = .object(["error": .string(error.localizedDescription)]) }
        var result = projectResult().object
        result["import"] = .object(imported.object.filter { $0.key != "rev" })
        result["jobs"] = .object(jobs)
        return .object(result)
    }

    // MARK: External agents

    /// Issues a fresh external-agent token and writes it to the 0600 token file, or removes both when the
    /// Settings switch is off. Called at launch and from Settings; the token survives project switches.
    func applyExternalAgentAccess(enabled: Bool) { automation.setExternalAgentAccess(enabled) }

    func removeExternalAgentToken() { automation.removeExternalAgentToken() }
}
