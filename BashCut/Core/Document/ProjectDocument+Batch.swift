import BashCutAutomation
import BashCutEditor
import BashCutEngine
import BashCutProject
import BashCutServices
import BashCutSession
import Foundation

/// Batch pipelines (P2-C1): `batch run` checks the pipeline, asks the user to approve the whole batch once and hands
/// it to the app-wide `BatchRunner`, which opens each item's project here and runs the steps through the same handlers
/// as the CLI.
extension ProjectDocument {
    var batches: BatchRunner { automation.batches }
    var batchPresets: BatchPresetStore { .user(applicationSupport: Self.libraryApplicationSupport) }

    func registerBatchCommands() {
        handleAuthored("batch.run") { document, arguments, author in
            try await document.startBatch(arguments, author: author)
        }
        handleAuthored("batch.retry") { document, arguments, author in
            try await document.retryBatch(arguments, author: author)
        }
        handle("batch.status") { document, arguments, _ in
            try await document.batchStatus(arguments)
        }
        handleAuthored("batch.cancel") { document, arguments, _ in
            document.markDeniedBatches()
            guard let id = arguments.optionalString("batch") ?? document.batches.active?.id else {
                throw RPCFailure(-32602, "No batch is running")
            }
            if document.batches.run(id)?.state == .awaitingApproval,
                document.privilegedApproval?.id == document.batches.approvals[id]
            {
                document.resolvePrivilegedApproval(false)
            }
            let cancelled = document.batches.cancel(id, jobs: document.jobs)
            guard cancelled || document.batches.run(id) != nil else { throw RPCFailure(-32602, "No batch \(id)") }
            return .object(["batch": .string(id), "cancelled": .bool(cancelled)])
        }
        handleAuthored("batch.presets") { document, arguments, _ in
            try document.batchPresetsCommand(arguments)
        }
    }

    private func startBatch(_ arguments: CommandArguments, author: Author) async throws -> JSONValue {
        markDeniedBatches()
        if let active = batches.active {
            throw RPCFailure(-32003, "Batch \(active.id) is \(active.state.rawValue); wait for it or batch cancel it",
                             category: .busyRunning)
        }
        let pipeline: BatchPipeline
        let items: [BatchItemSource]
        do {
            pipeline = try BatchEdit.pipeline(arguments, load: batchPresets.load).resolvingPaths(against: BatchEdit.base(arguments))
            try BatchRunner.check(pipeline) { [plugins] in plugins.action($0) != nil }
            items = try pipeline.items()
        } catch let error as ProjectError { throw RPCFailure(-32602, error.localizedDescription) }
        let leave = try BatchEdit.leave(arguments, dirty: dirty)
        let warnings = await BatchPreflight.check(pipeline, items: items, document: self).map(\.message)
        let id = batches.add(pipeline, items: items, awaitingApproval: !settings.agentActionsAutoApproved)
        var approvalArguments = BatchEdit.approvalArguments(pipeline, items: items, exports: ProjectSession.batchExports(pipeline))
        if !warnings.isEmpty { approvalArguments["warnings"] = warnings.joined(separator: " · ") }
        let approval: PrivilegedRequest
        do {
            approval = try queuePrivilegedApproval(
                method: "batch.run", author: author, arguments: approvalArguments
            ) { [weak self] in
                guard let self else { throw RPCFailure(-32000, "Editor closed") }
                batches.start(id, host: DocumentBatchHost(document: self, author: author), author: author, leave: leave)
            }
        } catch {
            batches.forget(id)
            throw error
        }
        if !approval.autoApproved {
            batches.approvals[id] = approval.id
            message = String(localized: "Waiting for approval: batch.run")
        }
        var result = batches.run(id)?.json(full: false).object ?? [:]
        result["approved"] = .bool(approval.autoApproved)
        result["warnings"] = .array(warnings.map(JSONValue.string))
        return .object(result)
    }

    private func retryBatch(_ arguments: CommandArguments, author: Author) async throws -> JSONValue {
        markDeniedBatches()
        if let active = batches.active {
            throw RPCFailure(-32003, "Batch \(active.id) is \(active.state.rawValue); wait for it or batch cancel it",
                             category: .busyRunning)
        }
        guard let id = arguments.optionalString("batch") ?? batches.runs.last(where: { !$0.retryableItems.isEmpty })?.id
        else { throw RPCFailure(-32602, "No batch has items to retry") }
        guard let run = batches.run(id) else { throw RPCFailure(-32602, "No batch \(id)") }
        let retryable = run.retryableItems
        guard !retryable.isEmpty else { throw RPCFailure(-32602, "Batch \(id) has no failed, cancelled or interrupted items") }
        let chosen = try BatchEdit.retryItems(arguments, retryable: retryable, batch: id)
        do {
            try BatchRunner.check(BatchEdit.presetCheckCopy(run.pipeline)) { [plugins] in plugins.action($0) != nil }
        } catch let error as ProjectError { throw RPCFailure(-32602, error.localizedDescription) }
        let leave = try BatchEdit.leave(arguments, dirty: dirty)
        let approvalArguments = BatchEdit.retryApprovalArguments(
            batch: id, pipeline: run.pipeline, names: chosen.map { run.items[$0].source.name })
        let approval = try queuePrivilegedApproval(
            method: "batch.retry", author: author, arguments: approvalArguments
        ) { [weak self] in
            guard let self else { throw RPCFailure(-32000, "Editor closed") }
            guard batches.retry(id, items: chosen, host: DocumentBatchHost(document: self, author: author), author: author,
                                leave: leave)
            else { throw RPCFailure(-32003, "Another batch is running", category: .busyRunning) }
        }
        if !approval.autoApproved { message = String(localized: "Waiting for approval: batch.retry") }
        return .object([
            "batch": .string(id), "items": .array(chosen.map { .integer($0 + 1) }),
            "approved": .bool(approval.autoApproved),
            "state": .string(batches.run(id)?.state.rawValue ?? "unknown"),
        ])
    }

    /// A run whose approval prompt is gone without starting was refused.
    func markDeniedBatches() {
        for (id, approval) in batches.approvals where privilegedApproval?.id != approval {
            batches.deny(id)
        }
    }

    private func batchStatus(_ arguments: CommandArguments) async throws -> JSONValue {
        markDeniedBatches()
        let status = try ProjectSession.batchStatusJSON(arguments, runs: batches.runs)
        // `all` lists every run (no `batch` field) and does not wait.
        guard let seconds = arguments.optionalInt("wait"), seconds > 0, let id = status.object["batch"]?.string else {
            return status
        }
        guard let waited = try await batches.wait(id, for: .seconds(seconds)) else { return .null }
        var result = waited.run.json().object
        result["changed"] = .bool(waited.changed)
        result["timedOut"] = .bool(!waited.changed && !waited.run.state.isFinished)
        return .object(result)
    }

    private func batchPresetsCommand(_ arguments: CommandArguments) throws -> JSONValue {
        try ProjectSession.batchPresetsCommand(arguments, store: batchPresets) { [plugins] pipeline in
            try BatchRunner.check(pipeline) { plugins.action($0) != nil }
        }
    }

    /// One export of the open project for an approved batch (`ProjectSession.startBatchExport`).
    func startBatchExport(
        preset name: String, fileName: String, options: [String: JSONValue], author: Author, replacing: Bool = false
    ) throws -> (job: String, file: URL) {
        try session.startBatchExport(preset: name, fileName: fileName, options: options, author: author, replacing: replacing)
    }
}
