import BashCutAutomation
import BashCutEditor
import BashCutPlugins
import BashCutProject
import BashCutServices
import Foundation

/// The `batch` commands of `bashcut-headless` (#758, spec 15 §6). A run starts only when a launch flag
/// (`--allow batch.run`), the headless policy of the pipeline's folder or the app's auto-approve setting allows it,
/// and that approval covers the batch's export steps, as in the app. The process runs the batch to its end (each item
/// in a `HeadlessBatchHost` project session) and keeps it in `HeadlessBatchRuns`, apart from the app's batch window;
/// `batch status`, `cancel` and `retry` from other processes read and act on that store.
@MainActor public final class HeadlessBatch {
    public struct Options {
        public var settings: SessionSettings
        public var author: Author
        /// `--allow`.
        public var allowed: Set<String>
        /// `--allow-overwrite`.
        public var allowsOverwrite: Bool
        /// The folder a pipeline given without `base` is decided by (its headless policy) and resolves against.
        public var workingDirectory: URL
        /// Where new projects go when the pipeline names no folder; nil uses the app's projects folder.
        public var defaultProjectsFolder: URL?

        public init(
            settings: SessionSettings, author: Author = .agent, allowed: Set<String> = [], allowsOverwrite: Bool = false,
            workingDirectory: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true),
            defaultProjectsFolder: URL? = nil
        ) {
            self.settings = settings
            self.author = author
            self.allowed = allowed
            self.allowsOverwrite = allowsOverwrite
            self.workingDirectory = workingDirectory
            self.defaultProjectsFolder = defaultProjectsFolder
        }
    }

    /// The `batch.*` methods a headless process answers.
    public static let methods: Set<String> = ["batch.run", "batch.retry", "batch.status", "batch.cancel", "batch.presets"]

    public let options: Options
    public let runs: HeadlessBatchRuns
    public let presets: BatchPresetStore
    private let plugins: CapabilityService?
    private let audit: @Sendable (AuditEvent) -> Void
    private let pollInterval: Duration

    public init(
        options: Options, runs: HeadlessBatchRuns, presets: BatchPresetStore, plugins: CapabilityService?,
        audit: @escaping @Sendable (AuditEvent) -> Void = { _ in }, pollInterval: Duration = .milliseconds(250)
    ) {
        self.options = options
        self.runs = runs
        self.presets = presets
        self.plugins = plugins
        self.audit = audit
        self.pollInterval = pollInterval
    }

    /// Answers one `batch.*` request; `batch.run` and `batch.retry` return when the run ended.
    public func handle(_ method: String, _ params: [String: JSONValue]) async throws -> JSONValue {
        let arguments = CommandArguments(try HeadlessBatchHost.validated(method, params))
        switch method {
        case "batch.run": return try await run(arguments)
        case "batch.retry": return try await retry(arguments)
        case "batch.status": return try await status(arguments)
        case "batch.cancel": return try cancel(arguments)
        case "batch.presets": return try ProjectSession.batchPresetsCommand(arguments, store: presets, check: Self.check)
        default: throw RPCFailure(-32601, "Unknown method \(method)")
        }
    }

    /// Throws for a pipeline a headless batch cannot run: what `BatchRunner.check` refuses, plugin actions (their
    /// hooks run only in the app), commands that need the app, and a brand kit (the app's library).
    public static func check(_ pipeline: BatchPipeline) throws {
        do {
            try BatchRunner.check(pipeline) { _ in false }
        } catch let error as ProjectError {
            throw RPCFailure(-32602, error.localizedDescription + " (plugin actions run only in the BashCut app)")
        }
        if pipeline.template.brand != nil {
            throw RPCFailure(-32602, "template.brand is applied only by the BashCut app; leave it out of a headless batch")
        }
        for step in pipeline.steps where step.action != BatchRunner.exportAction {
            guard CommandCatalog.spec(named: step.action)?.hosts == .any else {
                throw RPCFailure(
                    -32602, "Step \(step.action) runs only in the BashCut app; a headless batch runs commands listed "
                        + "with hosts any (bashcut commands --json) and export")
            }
        }
    }

    // MARK: Running

    private func run(_ arguments: CommandArguments) async throws -> JSONValue {
        let base = BatchEdit.base(arguments)
        let pipeline: BatchPipeline
        let items: [BatchItemSource]
        do {
            pipeline = try BatchEdit.pipeline(arguments, load: presets.load).resolvingPaths(against: base)
            try Self.check(pipeline)
            items = try pipeline.items()
        } catch let error as ProjectError { throw RPCFailure(-32602, error.localizedDescription) }
        let request = ApprovalRequest(
            method: "batch.run", author: options.author,
            arguments: BatchEdit.approvalArguments(pipeline, items: items, exports: ProjectSession.batchExports(pipeline)))
        let policy = try approve(request, folder: base ?? options.workingDirectory)
        try runs.prune()
        let id = BatchRunStatus.newID()
        let claim = try runs.claim(id)
        defer { claim.release() }
        let runner = BatchRunner(store: runs.store(id))
        _ = runner.add(pipeline, items: items, awaitingApproval: false, id: id)
        DebugLog.write(.batch, "\(id) started headless: \(items.count) items, \(pipeline.steps.count) steps")
        let host = makeHost()
        runner.start(id, host: host, author: options.author)
        return try await drive(id, runner: runner, host: host, policy: policy)
    }

    private func retry(_ arguments: CommandArguments) async throws -> JSONValue {
        let all = runs.runs()
        guard let id = arguments.optionalString("batch") ?? all.last(where: { !$0.retryableItems.isEmpty })?.id else {
            throw RPCFailure(-32602, "No headless batch has items to retry")
        }
        guard let kept = all.last(where: { $0.id == id }) else { throw RPCFailure(-32602, "No headless batch \(id)") }
        let retryable = kept.retryableItems
        guard !retryable.isEmpty else { throw RPCFailure(-32602, "Batch \(id) has no failed, cancelled or interrupted items") }
        let chosen = try BatchEdit.retryItems(arguments, retryable: retryable, batch: id)
        try Self.check(BatchEdit.presetCheckCopy(kept.pipeline))
        let request = ApprovalRequest(
            method: "batch.retry", author: options.author,
            arguments: BatchEdit.retryApprovalArguments(
                batch: id, pipeline: kept.pipeline, names: chosen.map { kept.items[$0].source.name }))
        let policy = try approve(request, folder: options.workingDirectory)
        let claim: HeadlessBatchRuns.Claim
        do {
            claim = try runs.claim(id)
        } catch let error as ProjectError {
            throw RPCFailure(-32003, error.localizedDescription, category: .busyRunning)
        }
        defer { claim.release() }
        let runner = BatchRunner(store: runs.store(id))
        let host = makeHost()
        guard runner.retry(id, items: chosen, host: host, author: options.author) else {
            throw RPCFailure(-32602, "Batch \(id) has nothing to retry")
        }
        DebugLog.write(.batch, "\(id) retried headless: \(chosen.count) items")
        return try await drive(id, runner: runner, host: host, policy: policy)
    }

    /// Decides `request` as a headless session would, with `folder`'s headless policy file; throws -32001 when
    /// nothing allows it. The approval or refusal is audited.
    private func approve(_ request: ApprovalRequest, folder: URL) throws -> String {
        let registry = CommandRegistry(host: .headless, audit: audit)
        let host = HeadlessSessionHost(
            settings: options.settings,
            policy: HeadlessPolicy(projectRoot: folder, allowed: options.allowed, allowsOverwrite: options.allowsOverwrite),
            registry: registry)
        return try host.approve(request) {}.policy ?? "app-settings"
    }

    private func makeHost() -> HeadlessBatchHost {
        HeadlessBatchHost(
            settings: options.settings, author: options.author, defaultProjectsFolder: options.defaultProjectsFolder,
            plugins: plugins, audit: audit)
    }

    /// Runs `id` to its end, cancelling it when `batch cancel` asks, and returns its full status.
    private func drive(_ id: String, runner: BatchRunner, host: HeadlessBatchHost, policy: String) async throws -> JSONValue {
        let ended = Flag()
        host.onFinished = { _ in ended.value = true }
        while !ended.value {
            if runs.cancelRequested(id) {
                runner.cancel(id, jobs: host.jobs)
                do { try runs.clearCancel(id) } catch {
                    DebugLog.error(.batch, "batch cancel request not cleared", error: error)
                }
            }
            do { try await Task.sleep(for: pollInterval) } catch {
                runner.cancel(id, jobs: host.jobs)
            }
        }
        runner.flush()
        guard let run = runner.run(id) else { throw RPCFailure(-32000, "Batch \(id) was lost") }
        DebugLog.write(.batch, "\(id) \(run.state.rawValue) headless: \(run.count(.completed))/\(run.items.count) done")
        var result = run.json().object
        result["approved"] = .bool(true)
        result["policy"] = .string(policy)
        return .object(result)
    }

    // MARK: Reading and cancelling

    private func status(_ arguments: CommandArguments) async throws -> JSONValue {
        let status: JSONValue
        do {
            status = try ProjectSession.batchStatusJSON(arguments, runs: runs.runs())
        } catch let error as RPCFailure where arguments.optionalString("batch") == nil {
            throw RPCFailure(-32602, "No headless batch has run", data: error.data)
        }
        guard let seconds = arguments.optionalInt("wait"), seconds > 0, let id = status.object["batch"]?.string,
            let start = runs.run(id)
        else { return status }
        let deadline = ContinuousClock.now + .seconds(seconds)
        var current = start
        while !current.state.isFinished, Self.mark(current) == Self.mark(start), ContinuousClock.now < deadline {
            try await Task.sleep(for: pollInterval)
            guard let next = runs.run(id) else { return .null }
            current = next
        }
        var result = current.json().object
        let changed = Self.mark(current) != Self.mark(start)
        result["changed"] = .bool(changed)
        result["timedOut"] = .bool(!changed && !current.state.isFinished)
        return .object(result)
    }

    private static func mark(_ run: BatchRunStatus) -> [String] {
        [run.state.rawValue] + run.items.map { "\($0.state.rawValue)/\($0.currentStep ?? -1)" }
    }

    /// Asks the process running the batch (default: the running one) to cancel it; that process cancels the running
    /// step's job and ends the items not run yet cancelled.
    private func cancel(_ arguments: CommandArguments) throws -> JSONValue {
        let all = runs.runs()
        guard let id = arguments.optionalString("batch") ?? all.last(where: { runs.isLive($0.id) })?.id else {
            throw RPCFailure(-32602, "No headless batch is running")
        }
        guard all.contains(where: { $0.id == id }) else { throw RPCFailure(-32602, "No headless batch \(id)") }
        let cancelled = try runs.requestCancel(id)
        return .object(["batch": .string(id), "cancelled": .bool(cancelled)])
    }
}

/// Whether a run ended, set by the host's `onFinished`.
@MainActor private final class Flag {
    var value = false
}
