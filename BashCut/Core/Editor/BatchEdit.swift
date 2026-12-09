import BashCutAutomation
import BashCutProject
import Foundation

/// The `batch` and batch-fix commands' logic that reads only the arguments and the pipeline (P2-C1, P2-C3, #695): the
/// pipeline and preset to run or save, how to leave the open project, which items a retry runs, what the approval
/// prompt lists and the presets listing. The document keeps the runner, approvals, preflight and commits.
public enum BatchEdit {
    /// The pipeline from `pipeline` or the saved preset `load` reads, with `inputs` replacing its inputs.
    public static func pipeline(
        _ arguments: CommandArguments, load: (String) throws -> BatchPipeline
    ) throws -> BatchPipeline {
        let given = arguments["pipeline"]
        let preset = arguments.optionalString("preset")
        guard (given == nil) != (preset == nil) else { throw RPCFailure(-32602, "Give a pipeline or a preset") }
        do {
            var pipeline = try given.map(BatchPipeline.init(json:)) ?? load(preset ?? "")
            if let inputs = arguments.optionalString("inputs") {
                pipeline.inputs = inputs.split(separator: ",").map { BatchInput(path: $0.trimmingCharacters(in: .whitespaces)) }
                    .filter { !$0.path.isEmpty }
            }
            return pipeline
        } catch let error as ProjectError { throw RPCFailure(-32602, error.localizedDescription) }
    }

    /// The folder relative pipeline paths resolve against: `base`, which the CLI sets to the pipeline file's folder.
    public static func base(_ arguments: CommandArguments) -> URL? {
        arguments.optionalString("base").map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    /// The first item's way out of the open project, checked now so an unsaved project fails the request, not the batch.
    public static func leave(_ arguments: CommandArguments, dirty: Bool) throws -> [String: JSONValue] {
        if arguments.bool("saveCurrent") { return ["saveCurrent": .bool(true)] }
        if arguments.bool("discardCurrent") { return ["discardCurrent": .bool(true)] }
        guard !dirty else {
            throw RPCFailure(
                -32602, "The open project has unsaved changes; pass saveCurrent or discardCurrent (CLI --save-current "
                    + "or --discard-current)")
        }
        return [:]
    }

    /// The steps as the approval prompt lists them: `1. label · 2. action`.
    public static func steps(_ pipeline: BatchPipeline) -> String {
        pipeline.steps.enumerated().map { "\($0 + 1). \($1.label ?? $1.action)" }.joined(separator: " · ")
    }

    /// What the `batch.run` approval prompt lists; `exports` are the presets each item exports.
    public static func approvalArguments(
        _ pipeline: BatchPipeline, items: [BatchItemSource], exports: [String]
    ) -> [String: String] {
        let files = items.filter { $0.kind == .file }.count
        var arguments = [
            "items": "\(items.count): \(files) new from files, \(items.count - files) existing projects",
            "steps": steps(pipeline), "on failure": pipeline.onFailure == .stop ? "stop the batch" : "skip the item",
            "output name": pipeline.outputName,
        ]
        if let name = pipeline.name { arguments["pipeline"] = name }
        if files > 0 { arguments["new projects in"] = pipeline.projectsFolder ?? "the projects folder" }
        if !exports.isEmpty { arguments["exports per item"] = exports.joined(separator: ", ") }
        return arguments
    }

    /// The items (0-based) `batch retry --items 1,3` runs: those given (1-based), else every retryable one.
    public static func retryItems(_ arguments: CommandArguments, retryable: [Int], batch id: String) throws -> [Int] {
        guard let list = arguments.optionalString("items") else { return retryable }
        let numbers = list.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        return try numbers.map { text in
            guard let number = Int(text), retryable.contains(number - 1) else {
                throw RPCFailure(-32602, "Item \(text) of batch \(id) cannot be retried; retryable: "
                                 + retryable.map { String($0 + 1) }.joined(separator: ","))
            }
            return number - 1
        }
    }

    /// What the `batch.retry` approval prompt lists: the batch, how many items (the first five named) and the steps.
    public static func retryApprovalArguments(
        batch id: String, pipeline: BatchPipeline, names: [String]
    ) -> [String: String] {
        [
            "batch": pipeline.name.map { "\(id) (\($0))" } ?? id,
            "items": "\(names.count): " + names.prefix(5).joined(separator: ", ")
                + (names.count > 5 ? " +\(names.count - 5)" : ""),
            "steps": steps(pipeline),
        ]
    }

    /// A preset may be saved without inputs; it is checked as if it had one.
    public static func presetCheckCopy(_ pipeline: BatchPipeline) -> BatchPipeline {
        var copy = pipeline
        if copy.inputs.isEmpty { copy.inputs = [BatchInput(path: "/")] }
        return copy
    }

    /// The pipeline `batch presets --pipeline` saves: named by `name`, without its inputs unless `keepInputs`, and
    /// with absolute paths, as the batch window has no pipeline file to resolve against.
    public static func presetToSave(_ given: JSONValue, arguments: CommandArguments) throws -> BatchPipeline {
        var pipeline = try BatchPipeline(json: given)
        pipeline.name = arguments.optionalString("name") ?? pipeline.name
        if !arguments.bool("keepInputs") { pipeline.inputs = [] }
        return try pipeline.resolvingPaths(against: base(arguments))
    }

    /// `batch presets`: each saved pipeline's name, steps, outputs and input count, and the folder.
    public static func presetsJSON(_ pipelines: [BatchPipeline], folder: URL) -> JSONValue {
        .object(["presets": .array(pipelines.map { pipeline in
            .object([
                "name": pipeline.name.map(JSONValue.string) ?? .null,
                "steps": .array(pipeline.steps.map { .string($0.label ?? $0.action) }),
                "outputs": .array(pipeline.template.outputs.map(JSONValue.string)),
                "inputs": .integer(pipeline.inputs.count),
            ])
        }), "folder": .string(folder.path)])
    }

    // MARK: Batch fixes

    /// `captions replace --find --with --match-case --whole-word`.
    public static func captionReplace(_ arguments: CommandArguments) throws -> CaptionReplace {
        CaptionReplace(
            find: try arguments.string("find"), replacement: arguments["with"]?.string ?? "",
            matchCase: arguments.bool("matchCase"), wholeWord: arguments.optionalBool("wholeWord") ?? true)
    }

    /// `captions style --style --word-style`: the textStyle fields to merge, and the word style (`none` is `.null`).
    public static func captionStyle(
        _ arguments: CommandArguments
    ) throws -> (style: [String: JSONValue]?, wordStyle: JSONValue?) {
        let style: [String: JSONValue]?
        switch arguments["style"] {
        case nil, .null?: style = nil
        case .object(let fields)?: style = fields
        default: throw RPCFailure(-32602, "style must be an object of textStyle fields")
        }
        return (style, arguments.optionalString("wordStyle").map { $0 == "none" ? JSONValue.null : .string($0) })
    }
}
