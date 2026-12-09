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

    /// Runs `method` against the saved project at `file`.
    public static func run(
        _ method: String, params: [String: JSONValue], file: URL, workspace: URL? = appWorkspace()
    ) throws -> JSONValue {
        guard ProjectReads.offlineMethods.contains(method) else {
            throw RPCFailure(
                -32000,
                "\(method) needs the running BashCut app: --offline answers only "
                    + ProjectReads.offlineMethods.sorted().joined(separator: ", ")
                    + " until headless sessions land (#756)")
        }
        let arguments = CommandArguments(params)
        if method == "media.list", arguments.bool("analysis") {
            throw RPCFailure(-32000, "media.list --analysis needs the running BashCut app until headless sessions land (#756)")
        }
        let project: Project
        do { project = try Project.decode(Data(contentsOf: file)) } catch {
            throw RPCFailure(-32602, "Could not read the project at \(file.path): \(error.localizedDescription)")
        }
        let result = try answer(method, arguments, project: project, file: file, workspace: workspace)
        guard case .object(var fields) = result else { return result }
        fields["source"] = .string("saved-file")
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
