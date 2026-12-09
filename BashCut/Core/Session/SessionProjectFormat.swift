import BashCutAutomation
import BashCutEngine
import BashCutProject
import Foundation

/// `project format` (#758): canvas, clip fill, output presets and content language, in the app and headless, so a
/// batch template's outputs apply to projects a headless batch creates.
extension ProjectSession {
    func registerFormatCommands(_ commands: inout SessionCommands) {
        commands.handleAuthored("project.format") { session, arguments, author in
            try session.formatCommand(arguments, author: author)
        }
    }

    /// Changes the canvas (toolbar format menu, `project format`) as one undoable edit, keeping the short side
    /// unless `shortSide` is given.
    @discardableResult
    public func setCanvas(
        _ canvas: ProjectSetup.Canvas, shortSide: Int? = nil, author: Author = .user, baseRevision: Int? = nil
    ) throws -> Int {
        let side = shortSide ?? min(project.width, project.height)
        let size = canvas.dimensions(shortSide: side)
        guard size.width != project.width || size.height != project.height else { return project.revision }
        return try commit(
            .setFormat(width: size.width, height: size.height), label: "Canvas: \(Self.canvasName(canvas))",
            author: author, baseRevision: baseRevision)
    }

    public nonisolated static func canvasName(_ canvas: ProjectSetup.Canvas) -> String {
        switch canvas {
        case .portrait: "Portrait 9:16"
        case .landscape: "Landscape 16:9"
        case .square: "Square 1:1"
        }
    }

    /// Whether clips fill the frame (cropping) or fit inside it by default (format menu, `project format --clips`).
    @discardableResult
    public func setClipFill(_ fill: Bool, author: Author = .user, baseRevision: Int? = nil) throws -> Int {
        guard project.clipsFill != fill else { return project.revision }
        return try commit(
            .setProjectProperties(patch: ["clipFill": .bool(fill)]),
            label: fill ? "Clips fill the frame" : "Clips fit inside the frame", author: author,
            baseRevision: baseRevision)
    }

    /// The export presets the project is made for (`output.presets`, #441): format menu › Platform and
    /// `project format --outputs`. Unknown names are refused; an empty list clears them.
    @discardableResult
    public func setOutputPresets(_ presets: [String], author: Author = .user, baseRevision: Int? = nil) throws -> Int {
        if let unknown = presets.first(where: { ExportPreset(argument: $0) == nil }) {
            throw RPCFailure(-32602, "Unknown export preset \(unknown); use \(OutputPresetName.all.joined(separator: ", "))")
        }
        let names = presets.compactMap { ExportPreset(argument: $0)?.argument }
        guard names != project.outputPresets else { return project.revision }
        var output = project["output"]?.object ?? [:]
        output["presets"] = .array(names.map(JSONValue.string))
        return try commit(
            .setProjectProperties(patch: ["output": .object(output)]), label: "Change output platform", author: author,
            baseRevision: baseRevision)
    }

    /// The project's content language (`none` clears it), one undoable edit; a tag that is not BCP 47-shaped is refused.
    public func setContentLanguage(_ tag: String, author: Author, baseRevision: Int?) throws {
        let value = tag.trimmingCharacters(in: .whitespaces)
        let cleared = value.isEmpty || value == "none"
        guard cleared || Project.isLanguageTag(value) else {
            throw RPCFailure(-32602, "language must be a BCP 47 tag such as vi, en or en-US, or none")
        }
        guard (cleared ? nil : value) != project["contentLanguage"]?.string else { return }
        _ = try commit(
            .setProjectProperties(patch: ["contentLanguage": cleared ? .null : .string(value)]),
            label: "Change content language", author: author, baseRevision: baseRevision)
    }

    /// `project format`: canvas, clip fill and output presets, each its own undoable edit.
    public func formatCommand(_ arguments: CommandArguments, author: Author) throws -> JSONValue {
        let canvas = arguments.optionalString("canvas")
        let clips = arguments.optionalString("clips")
        let outputs = arguments.optionalString("outputs")
        let language = arguments.optionalString("language")
        guard canvas != nil || clips != nil || outputs != nil || language != nil else {
            throw RPCFailure(-32602, "Give canvas, clips, outputs, language or several")
        }
        var baseRevision: Int? = try arguments.int("baseRev")
        if let canvas {
            guard let value = ProjectSetup.Canvas(rawValue: canvas) else { throw RPCFailure(-32602, "Unknown canvas") }
            try setCanvas(
                value, shortSide: arguments.optionalString("resolution").flatMap(Int.init), author: author,
                baseRevision: baseRevision)
            baseRevision = nil
        }
        if let clips {
            try setClipFill(clips == "fill", author: author, baseRevision: baseRevision)
            baseRevision = nil
        }
        if let outputs {
            let names = outputs.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            try setOutputPresets(names, author: author, baseRevision: baseRevision)
            baseRevision = nil
        }
        if let language {
            try setContentLanguage(language, author: author, baseRevision: baseRevision)
        }
        return .object([
            "contentLanguage": project["contentLanguage"] ?? .null,
            "outputs": .array(project.outputPresets.map(JSONValue.string)),
            "rev": .integer(project.revision), "width": .integer(project.width),
            "height": .integer(project.height), "clips": .string(project.clipsFill ? "fill" : "fit"),
        ])
    }
}
