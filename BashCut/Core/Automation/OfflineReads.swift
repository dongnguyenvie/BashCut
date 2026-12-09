import BashCutProject
import Foundation

/// `bashcut --offline` (#755, headless H0): answers `ProjectReads.offlineMethods` from the saved project file in the
/// CLI process, with no app and no engine. It takes no lock and never writes; every object result carries
/// `"source": "saved-file"`, since unsaved changes in an open app are not seen.
public enum OfflineReads {
    /// The app's defaults domain (its bundle identifier) and the key of its agent workspace setting, which media
    /// paths outside the project folder resolve against.
    static let appDefaultsDomain = "app.bashcut"
    static let workspaceKey = "agentWorkspace"

    /// The project file to read: `--project`, else `BASHCUT_PROJECT`, else `project.bashcut.json` in `directory`.
    public static func projectFile(
        option: String?, environment: [String: String] = ProcessInfo.processInfo.environment,
        directory: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    ) throws -> URL {
        let path = [option, environment["BASHCUT_PROJECT"]].compactMap { $0 }.first { !$0.isEmpty }
        let named = path.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, relativeTo: directory) }
        guard let file = ProjectFiles.projectFile(for: named ?? directory) else {
            let place = named.map(\.path) ?? directory.path
            throw RPCFailure(
                -32602,
                "No BashCut project at \(place): pass --project PATH (a project folder or project.bashcut.json) "
                    + "or set BASHCUT_PROJECT")
        }
        return file
    }

    /// The app's agent workspace, read from its defaults; nil when it has none.
    public static func appWorkspace() -> URL? {
        UserDefaults(suiteName: appDefaultsDomain)?.string(forKey: workspaceKey).map { URL(fileURLWithPath: $0) }
    }

    /// Where `bashcut --offline` answers a command.
    public enum Route: Equatable, Sendable {
        /// In the CLI process, from the saved file (`run`).
        case local
        /// In a one-shot `bashcut-headless run`, which opens a project session (spec 15 §3.2, H1+).
        case headless
        /// In `bashcut-headless batch` or `create`, with no project (#758): batches and new project folders.
        case projectless
        /// Nowhere without the app.
        case app
    }

    /// The commands `bashcut --offline` answers without a project (#758).
    public static let projectlessMethods: Set<String> = [
        "batch.run", "batch.retry", "batch.status", "batch.cancel", "batch.presets", "project.create",
    ]

    public static func route(_ method: String, params: [String: JSONValue]) -> Route {
        if projectlessMethods.contains(method) { return .projectless }
        let analysis = method == "media.list" && CommandArguments(params).bool("analysis")
        if ProjectReads.offlineMethods.contains(method), !analysis { return .local }
        return CommandCatalog.sessionCommands.contains(method) ? .headless : .app
    }

    /// Runs `method` against the saved project at `file`. When the app has the project open, object results carry
    /// `"openIn": "app"`: unsaved changes there are not in the file.
    public static func run(
        _ method: String, params: [String: JSONValue], file: URL, workspace: URL? = appWorkspace()
    ) throws -> JSONValue {
        guard route(method, params: params) == .local else {
            throw RPCFailure(
                -32000,
                "\(method) is not a saved-file read: --offline answers only "
                    + ProjectReads.offlineMethods.sorted().joined(separator: ", "))
        }
        let arguments = CommandArguments(params)
        let project: Project
        do { project = try Project.decode(Data(contentsOf: file)) } catch {
            throw RPCFailure(-32602, "Could not read the project at \(file.path): \(error.localizedDescription)")
        }
        let result = try answer(method, arguments, project: project, file: file, workspace: workspace)
        guard case .object(var fields) = result else { return result }
        fields["source"] = .string("saved-file")
        if case .held(let holder) = ProjectLocks.probe(file), holder?.host == .app { fields["openIn"] = .string("app") }
        return .object(fields)
    }

    private static func answer(
        _ method: String, _ arguments: CommandArguments, project: Project, file: URL, workspace: URL?
    ) throws -> JSONValue {
        let root = file.deletingLastPathComponent()
        let result: JSONValue
        switch method {
        case "project.get": result = ProjectReads.project(project)
        case "timeline.get": result = ProjectReads.timeline(project, arguments)
        case "timeline.changes":
            result = try ProjectReads.changes(ProjectFiles.savedHistory(of: project, file: file).history, arguments)
        case "schema.get": result = ProjectReads.schema
        case "media.list": result = ProjectReads.mediaList(project) { ProjectReads.savedProxyState($0, root: root) }
        case "captions.find":
            let transcripts = ProjectReads.storedTranscripts(project, root: root, workspace: workspace)
            result = ProjectReads.findSpoken(try arguments.string("text"), in: project, transcripts: transcripts)
        default:
            let transcripts = arguments.bool("heard")
                ? ProjectReads.storedTranscripts(
                    project, root: root, workspace: workspace, media: arguments.optionalString("media"))
                : [:]
            result = ProjectReads.transcriptWords(project, arguments, transcripts: transcripts)
        }
        return result
    }
}
