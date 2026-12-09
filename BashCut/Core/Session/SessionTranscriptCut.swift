import BashCutAutomation
import BashCutProject
import Foundation

/// `transcript.cut` (#784): heard words removed from the timeline as one undoable edit, in the app and headless.
extension ProjectSession {
    func registerTranscriptCutCommands(_ commands: inout SessionCommands) {
        commands.handleAuthored("transcript.cut") { session, arguments, author in
            try await session.transcriptCut(arguments, author: author)
        }
    }

    private func transcriptCut(_ arguments: CommandArguments, author: Author) async throws -> JSONValue {
        let baseRevision = try arguments.int("baseRev")
        guard baseRevision == project.revision else {
            throw ProjectError.staleRevision(expected: baseRevision, actual: project.revision)
        }
        let media = arguments.optionalString("media")
        let fps = project.fps
        let half = Int((fps.value / 2).rounded())
        let cut = try TranscriptCut.plan(
            project, transcripts: await heardTranscripts(media: media), media: media,
            indices: try Self.wordIndices(arguments.optionalString("words") ?? ""),
            ids: (arguments.optionalString("ids") ?? "").split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty },
            pad: arguments.optionalInt("pad") ?? 2, mergeGap: arguments.optionalInt("mergeGap") ?? half)
        let label = arguments.optionalString("label")
            ?? "Cut \(cut.ranges.flatMap(\.words).count) words"
        let operation = cut.operation(label: label, author: author)
        await loadReviewTranscripts()
        var fields: [String: JSONValue] = [
            "ranges": cut.json(fps: fps), "frames": .integer(cut.frames),
            "words": .integer(cut.ranges.reduce(0) { $0 + $1.words.count }),
        ]
        if arguments.bool("dryRun") {
            guard case .object(let projected) = try dryRunEdit(operation, author: author, baseRevision: baseRevision)
            else { throw RPCFailure(-32603, "Dry run returned no object") }
            fields.merge(projected) { mine, _ in mine }
            fields["op"] = operation.json
            if let scope = host?.agentScopePreview(operation, author: author) { fields["outsideScope"] = scope }
            return .object(fields)
        }
        let previous = project.duration
        let result = try commitEdit(
            operation, label: label, author: author, baseRevision: baseRevision, note: try Self.editNote(arguments))
        fields["rev"] = .integer(result.revision)
        fields["changed"] = .bool(result.changed)
        fields["duration"] = .integer(project.duration)
        fields["previousDuration"] = .integer(previous)
        fields["cutsInsideWord"] = .array(TimelineReview.wordCutIssues(project, transcripts: reviewTranscripts).map {
            .object(["id": .string($0.id), "frame": .integer($0.frame), "detail": .string($0.detail)])
        })
        return .object(fields)
    }

    /// `3,5,7-9` as indices.
    static func wordIndices(_ text: String) throws -> [Int] {
        try text.split(separator: ",").flatMap { part -> [Int] in
            let bounds = part.split(separator: "-", omittingEmptySubsequences: false)
                .map { Int($0.trimmingCharacters(in: .whitespaces)) }
            switch bounds.count {
            case 1: if let index = bounds[0], index >= 0 { return [index] }
            case 2: if let low = bounds[0], let high = bounds[1], low >= 0, high >= low, high - low < 100_000 {
                return Array(low...high)
            }
            default: break
            }
            throw RPCFailure(-32602, "words takes indices like 3,5,7-9; \(part) is not one")
        }
    }
}
