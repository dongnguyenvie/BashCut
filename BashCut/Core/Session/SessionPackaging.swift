import BashCutAutomation
import BashCutProject
import Foundation

/// Chapters per output (P1-F3), in the project's `render` folder. Covers stay in the app: they draw stills of the
/// composed frame.
extension ProjectSession {
    func registerPackagingCommands(_ commands: inout SessionCommands) {
        commands.handle("export.chapters") { session, arguments, _ in try session.chaptersCommand(arguments) }
    }

    /// `export.chapters`: the chapter list from the section markers and the platform's rule; with `write`, saved in
    /// `render/chapters-<platform>.txt`.
    public func chaptersCommand(_ arguments: CommandArguments) throws -> JSONValue {
        let id = arguments.optionalString("platform") ?? "youtube"
        guard let platform = OutputPlatform.named(id) else { throw RPCFailure(-32602, "Unknown platform \(id)") }
        var result = OutputPackaging.chapters(project, platform: platform).object
        if arguments.bool("write") {
            let url = try renderFolder().appendingPathComponent("chapters-\(platform.id).txt")
            try (result["text"]?.string ?? "").write(to: url, atomically: true, encoding: .utf8)
            result["path"] = .string(url.path)
        }
        return .object(result)
    }

    /// The project's `render` folder, made on first use.
    public func renderFolder() throws -> URL {
        guard let root = fileURL?.deletingLastPathComponent() else { throw RPCFailure(-32602, "Save the project first") }
        let folder = root.appendingPathComponent("render", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
}
