import BashCutAutomation
import BashCutProject
import BashCutServices
import Foundation

/// Timeline edits both hosts run (spec 15 §7.1 step 5): `timeline.apply` with its dry run and fingerprint,
/// `timeline.cut-range`, undo and redo.
extension ProjectSession {
    /// The item selected in the host's view; nil headless, where a command needs its item named.
    public var selectedID: String? { host?.viewState?.selection }
    /// Every item selected in the host's view; empty headless.
    public var selectedIDs: [String] { host?.viewState?.selectedItems ?? [] }
    /// The host's playhead; 0 headless.
    public var playhead: Int { host?.viewState?.playhead ?? 0 }

    func registerEditCommands(_ commands: inout SessionCommands) {
        commands.handleAuthored("timeline.apply") { session, arguments, author in
            let label = try arguments.string("label")
            let ops = try WireOperations.decode(arguments.value("ops"), project: session.project)
            let baseRevision = try arguments.int("baseRev")
            let fingerprint = try EditFingerprint.of(ops, baseRevision: baseRevision)
            let operation = EditOperation.group(label: label, author: author, ops: ops)
            let warnings = ProjectSchema.unreadFieldWarnings(ops)
            if arguments.bool("dryRun") {
                await session.loadReviewTranscripts()
                guard case .object(var fields) = try session.dryRunEdit(operation, author: author, baseRevision: baseRevision)
                else { throw RPCFailure(-32603, "Dry run returned no object") }
                fields["fingerprint"] = .string(fingerprint)
                if !warnings.isEmpty { fields["warnings"] = .array(warnings) }
                if let scope = session.host?.agentScopePreview(operation, author: author) { fields["outsideScope"] = scope }
                return .object(fields)
            }
            if let expected = arguments.optionalString("expectFingerprint"), expected != fingerprint {
                throw RPCFailure(-32602, "The ops or baseRev differ from the dry run that was reviewed", data: .object([
                    "expected": .string(expected), "actual": .string(fingerprint),
                    "remediation": .object([
                        "command": .string("timeline.apply"),
                        "hint": .string("Dry-run these ops, review the result, then apply with its fingerprint."),
                    ]),
                ]))
            }
            let result = try session.commitEdit(
                operation, label: label, author: author, baseRevision: baseRevision, note: try Self.editNote(arguments))
            var fields: [String: JSONValue] = [
                "rev": .integer(result.revision), "changed": .bool(result.changed), "fingerprint": .string(fingerprint),
            ]
            if !warnings.isEmpty { fields["warnings"] = .array(warnings) }
            return .object(fields)
        }
        commands.handleAuthored("timeline.cut-range") { session, arguments, author in
            try await session.cutRange(arguments, author: author)
        }
        commands.handleAuthored("timeline.undo") { session, arguments, author in
            .object(["rev": .integer(try session.commitUndo(author: author, baseRevision: arguments.int("baseRev")))])
        }
        commands.handleAuthored("timeline.redo") { session, arguments, author in
            .object(["rev": .integer(try session.commitRedo(author: author, baseRevision: arguments.int("baseRev")))])
        }
        registerLayerCommands(&commands)
        registerSpeedCommands(&commands)
        registerVolumeCommands(&commands)
        registerRampCommands(&commands)
        registerMotionCommands(&commands)
        registerCaptionWordCommands(&commands)
        registerBatchFixCommands(&commands)
        registerAdjustmentCommands(&commands)
        registerTextLineCommands(&commands)
        registerBackdropCommands(&commands)
        registerItemTransitionCommands(&commands)
        registerTranscriptCutCommands(&commands)
        registerReframeCommands(&commands)
    }

    /// `timeline.cut-range`: one `rippleDeleteRange` over every layer (or `tracks`), with timeline.apply's dry run.
    private func cutRange(_ arguments: CommandArguments, author: Author) async throws -> JSONValue {
        let from = try arguments.int("from"), to = try arguments.int("to")
        guard to > from else { throw RPCFailure(-32602, "to must be after from") }
        func layers(_ name: String) throws -> [String]? {
            guard let text = arguments.optionalString(name) else { return nil }
            if text == "none" { return [] }
            return try text.split(separator: ",").map { part in
                let id = project.resolveTrackReference(part.trimmingCharacters(in: .whitespaces))
                guard project.tracks.contains(where: { $0.id == id }) else { throw RPCFailure(-32602, "Unknown layer \(part)") }
                return id
            }
        }
        let operation = EditOperation.rippleDeleteRange(
            from: from, to: to, tracks: try layers("tracks"), continuous: try layers("continuous"))
        let label = arguments.optionalString("label")
            ?? "Cut \(Timecode.string(from, fps: project.fps))–\(Timecode.string(to, fps: project.fps))"
        let baseRevision = try arguments.int("baseRev")
        await loadReviewTranscripts()
        if arguments.bool("dryRun") {
            guard case .object(var fields) = try dryRunEdit(operation, author: author, baseRevision: baseRevision) else {
                throw RPCFailure(-32603, "Dry run returned no object")
            }
            fields["op"] = operation.json
            if let scope = host?.agentScopePreview(operation, author: author) { fields["outsideScope"] = scope }
            return .object(fields)
        }
        let previous = project.duration
        let result = try commitEdit(
            operation, label: label, author: author, baseRevision: baseRevision, note: try Self.editNote(arguments))
        return .object([
            "rev": .integer(result.revision), "changed": .bool(result.changed), "op": operation.json,
            "duration": .integer(project.duration), "previousDuration": .integer(previous),
            "cutsInsideWord": .array(TimelineReview.wordCutIssues(project, transcripts: reviewTranscripts).map { issue in
                .object(["id": .string(issue.id), "frame": .integer(issue.frame), "detail": .string(issue.detail)])
            }),
        ])
    }

    /// `why` and `evidence` of an edit command (P2-G3), bounded so the history journal stays small.
    public static func editNote(_ arguments: CommandArguments) throws -> EditNote? {
        let why = arguments.optionalString("why")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let evidence = (arguments.optionalString("evidence") ?? "").split(separator: ";")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard (why?.count ?? 0) <= 500 else { throw RPCFailure(-32602, "why must be at most 500 characters") }
        guard evidence.count <= 20, evidence.allSatisfy({ $0.count <= 200 }) else {
            throw RPCFailure(-32602, "evidence takes at most 20 entries of 200 characters each")
        }
        let note = EditNote(why: why?.isEmpty == true ? nil : why, evidence: evidence)
        return note.isEmpty ? nil : note
    }
}
