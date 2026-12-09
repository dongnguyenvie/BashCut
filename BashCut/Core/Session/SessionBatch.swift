import BashCutAutomation
import BashCutEditor
import BashCutEngine
import BashCutProject
import BashCutServices
import BashCutStorage
import Foundation

/// The batch commands' logic both hosts share (P2-C1, #758): an approved batch's export of the open project, the
/// setup `project.create` builds, the presets command and which presets a pipeline exports. The app's runner, window
/// and approval sheet stay in the document; the headless runner is `HeadlessBatch`.
public extension ProjectSession {
    /// One export of the open project for an approved batch. The graphics-draft guard applies; the draft-audit
    /// guard does not, as the user approved the batch and each result is a project to open and fix (D4). `replacing`
    /// writes over a file of that name, as `export start --overwrite` does.
    func startBatchExport(
        preset name: String, fileName: String, options: [String: JSONValue], author: Author, replacing: Bool = false
    ) throws -> (job: String, file: URL) {
        let preset = try Self.exportPreset(name)
        guard let root = projectRoot else { throw RPCFailure(-32602, "Save the project before exporting") }
        guard project.duration > 0 else { throw RPCFailure(-32602, "The timeline is empty") }
        if let failure = WorkflowChecklist.graphicsDraftGuard(project) { throw Self.guardFailure(failure) }
        let directory = root.appendingPathComponent("render", isDirectory: true)
        let includeSubRip = options["includeSRT"]?.bool ?? false
        let available = ExportRequest.availableName(
            fileName, preset: preset, directory: directory, includeSubRip: includeSubRip,
            reserved: exports.queue.reservedOutputs, ignoringFiles: replacing)
        let job = try startExportAuthorized(
            name: available, preset: preset, directory: directory, includeSubRip: includeSubRip,
            normalizeAudio: options["normalizeAudio"]?.bool ?? false, author: author,
            videoBitRate: options["bitrate"]?.double.map { Int($0 * 1_000_000) },
            withoutRoles: try Self.exportWithoutRoles(options["without"]?.string))
        return (job, directory.appendingPathComponent(available).appendingPathExtension(preset.fileExtension))
    }

    /// What `project.create` makes: the setup, the folder it goes in, the footage folder to link and the one footage
    /// file to import (a footage file links its folder). `defaultFolder` is the projects folder when no `directory`.
    nonisolated static func projectCreation(
        _ arguments: CommandArguments, defaultFolder: URL
    ) throws -> (setup: ProjectSetup, parent: URL, footage: URL?, file: URL?) {
        var setup = ProjectSetup()
        setup.name = try arguments.string("name")
        let canvas = try arguments.string("canvas")
        setup.canvasFromFirstClip = canvas == "auto"
        setup.canvas = ProjectSetup.Canvas(rawValue: canvas) ?? .portrait
        setup.resolution = Int(try arguments.string("resolution")).flatMap(ProjectSetup.Resolution.init) ?? .fullHD
        setup.rate = ProjectSetup.Rate(rawValue: try arguments.string("fps")) ?? .ntsc
        setup.contentLanguage = arguments.optionalString("language") ?? ""
        let parent = arguments.optionalString("directory")
            .map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true).standardizedFileURL }
            ?? defaultFolder
        let given = arguments.optionalString("footage").map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
        let file = try given.flatMap { url in try isFolder(url) ? nil : url }
        let footage = given.map { file == nil ? URL(fileURLWithPath: $0.path, isDirectory: true) : $0.deletingLastPathComponent() }
        return (setup, parent, footage, file)
    }

    /// Creates a project folder as `project.create` does, without opening it: the default projects folder is made on
    /// first use; any other parent must already exist, so a mistyped path fails.
    static func createProject(
        _ setup: ProjectSetup, in parent: URL, footage: URL?, defaultFolder: URL, storage: ProjectStorage = ProjectStorage()
    ) async throws -> CreatedProject {
        if parent.standardizedFileURL == defaultFolder.standardizedFileURL {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        }
        return try await storage.create(setup, in: parent, footage: footage)
    }

    /// The presets each item of `pipeline` exports.
    static func batchExports(_ pipeline: BatchPipeline) -> [String] {
        pipeline.steps.filter { $0.action == BatchRunner.exportAction }.flatMap { BatchRunner.presets($0, pipeline) }
    }

    /// `batch.presets`: lists, shows, removes or saves (after `check`) the user's batch presets in `store`.
    static func batchPresetsCommand(
        _ arguments: CommandArguments, store: BatchPresetStore, check: (BatchPipeline) throws -> Void
    ) throws -> JSONValue {
        do {
            if let name = arguments.optionalString("remove") {
                return .object(["removed": .bool(try store.remove(name)), "name": .string(name)])
            }
            if let name = arguments.optionalString("get") { return try store.load(name).json }
            if let given = arguments["pipeline"] {
                let pipeline = try BatchEdit.presetToSave(given, arguments: arguments)
                try check(BatchEdit.presetCheckCopy(pipeline))
                let url = try store.save(pipeline)
                return .object(["saved": .string(pipeline.name ?? ""), "path": .string(url.path)])
            }
        } catch let error as ProjectError { throw RPCFailure(-32602, error.localizedDescription) }
        return BatchEdit.presetsJSON(store.list(), folder: store.root)
    }

    /// `batch.status` of `runs` (oldest first): one run (`batch`, else the newest), or all with `all`.
    static func batchStatusJSON(_ arguments: CommandArguments, runs: [BatchRunStatus]) throws -> JSONValue {
        if arguments.bool("all"), arguments.optionalString("batch") == nil {
            return .object(["batches": .array(runs.reversed().map { $0.json(full: false) })])
        }
        guard let id = arguments.optionalString("batch") ?? runs.last?.id else {
            throw RPCFailure(-32602, "No batch has run in this session")
        }
        guard let run = runs.last(where: { $0.id == id }) else { throw RPCFailure(-32602, "No batch \(id)") }
        return run.json()
    }
}
