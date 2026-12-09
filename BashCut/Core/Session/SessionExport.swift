import BashCutAutomation
import BashCutEngine
import BashCutPlugins
import BashCutProject
import BashCutServices
import Foundation

/// Queuing an export and what the session keeps from a finished one (spec 15 §2.1); the host shows it.
public extension ProjectSession {
    /// Validates and queues an export of the project as it is now; returns the job ID.
    @discardableResult
    func startExportAuthorized(
        name: String, preset: ExportPreset, directory: URL, includeSubRip: Bool,
        normalizeAudio: Bool = false, author: Author = .user, videoBitRate: Int? = nil, withoutRoles: Set<String> = []
    ) throws -> String {
        guard let root = projectRoot else { throw ProjectError.invalid("Save the project before exporting") }
        try host?.checkExportable(normalizeAudio: normalizeAudio)
        let blocking = TimelineReview.blockingExport(project, issues: reviewIssues())
        if !blocking.isEmpty {
            throw ProjectError.invalid("review.blockExport stops the export while these are open: "
                + blocking.map(\.id).joined(separator: ", "))
        }
        var request = try ExportRequest(
            project: withoutRoles.isEmpty ? project : project.muting(roles: withoutRoles), root: root,
            workspace: host?.sessionSettings.workspace, name: name, preset: preset,
            directory: directory, includeSubRip: includeSubRip, normalizeAudio: normalizeAudio,
            reserved: exports.queue.reservedOutputs)
        request.videoBitRate = videoBitRate
        request.withoutRoles = withoutRoles
        request.transcripts = reviewTranscripts
        let queued = exports.isRunning
        let generation = generation
        let job = try exports.enqueue(request, author: author) { [weak self] result in
            guard let self, generation == self.generation else { return }
            if case .success(let outcome) = result {
                finishExport(request, outcome: outcome)
                logAutoStage("export", evidence: [
                    request.output.path, "\(preset.rawValue) export finished",
                    normalizeAudio ? "loudness measured and normalized" : "loudness not measured (no normalize-audio)",
                ], author: author)
            } else if case .failure(let error) = result, !JobCenter.isCancellation(error) {
                DebugLog.error(.export, "export failed", item: preset.rawValue, error: error, detail: request.output.path)
            }
            host?.exportFinished(request, result: result, author: author)
        }
        DebugLog.write(.export, "queued \(job) \(preset.rawValue) → \(request.output.path)")
        host?.exportQueued(request, job: job, queued: queued, author: author)
        return job
    }

    /// Runs `export` at once, or after `steps` as one job through the host; returns the steps' job, if any.
    @discardableResult
    func runExport(
        after steps: [ExportStepRun], name: String, author: Author,
        _ export: @escaping @MainActor @Sendable () throws -> JSONValue
    ) throws -> String? {
        guard !steps.isEmpty else {
            _ = try export()
            return nil
        }
        guard let host else { throw RPCFailure(-32000, "Project session closed") }
        return try host.startExportSteps(steps, name: name, author: author, then: export)
    }

    /// Refuses an agent's final export while the workflow's draft guards fail (graphics still drafts unless
    /// `graphics` is false, or a draft never reviewed).
    func checkExportGuards(preset: ExportPreset, author: Author, graphics: Bool = true) throws {
        guard author != .user, preset != .quickDraft else { return }
        if graphics, let failure = WorkflowChecklist.graphicsDraftGuard(project) { throw Self.guardFailure(failure) }
        if let log = runLog, let failure = WorkflowChecklist.draftGuard(project, entries: log.entries()) {
            throw Self.guardFailure(failure)
        }
    }

    /// A failed workflow guard as the typed error the agent reads, with the command that fixes it.
    static func guardFailure(_ failure: WorkflowChecklist.GuardFailure) -> RPCFailure {
        var data = failure.details
        data["remediation"] = .object(["command": .string(failure.command)])
        return RPCFailure(
            -32003, failure.message,
            category: RPCErrorCategory(rawValue: failure.category) ?? .auditMissing, data: data)
    }

    /// Records a finished export for review: its loudness, the last render and the delivered file's QC. A version
    /// without some of the sound is not the edit's mix, so it stays out of review.
    private func finishExport(_ request: ExportRequest, outcome: ExportOutcome) {
        guard request.withoutRoles.isEmpty else {
            DebugLog.write(.export, "done \(outcome.receipt.url.path) without \(request.withoutRoles.sorted().joined(separator: ","))")
            return
        }
        let current = project.revision == request.source.revision
        let revision = current ? project.revision : request.source.revision
        // The export's loudness gain stays in the file it wrote: storing it in the project bumped the revision (the
        // agent's next edit failed as stale) and stacked under the next export's own measurement.
        recordReviewLoudness(outcome.finalMeasurement, revision: revision, preset: request.preset, measured: request.source)
        lastRender = (outcome.receipt.url, revision)
        measureDelivered(request, url: outcome.receipt.url, revision: revision)
        DebugLog.write(.export, "done \(outcome.receipt.url.path)")
    }

    /// Measures the written file in the background (P1-E6); review reads it for the revision it shows.
    private func measureDelivered(_ request: ExportRequest, url: URL, revision: Int) {
        let preset = request.preset.argument
        let fps = request.project.fps.value
        let size = (request.project.width, request.project.height)
        Task { [weak self] in
            do {
                let facts = try await DeliveredQC.measure(url, revision: revision, preset: preset, expectedFps: fps, expectedSize: size)
                guard let self else { return }
                deliveredQC.removeAll { $0.preset == preset }
                deliveredQC.append(facts)
                onDeliveredQC?()
                DebugLog.write(.export, "qc \(preset): drift \(facts.drift ?? 0) black \(facts.black.count) silence \(facts.silence.count)")
            } catch {
                DebugLog.error(.export, "delivered QC failed", error: error)
            }
        }
    }
}
