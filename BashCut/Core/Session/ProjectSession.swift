import BashCutAutomation
import BashCutEngine
import BashCutProject
import BashCutServices
import BashCutStorage
import Foundation
import Observation

/// One open project, whichever process hosts it (spec 15 §2): its history and the only way edits enter it, the
/// save state, the session lock, jobs, exports, proxies and review state. The app's `ProjectDocument` holds one and
/// adds the window; a headless host holds one and nothing else. What differs between the two goes through `host`.
@MainActor @Observable
public final class ProjectSession {
    /// Mutated only through `commitEdit`, `commitUndo`/`commitRedo`, `replaceHistory` and `reset`.
    public private(set) var history = ProjectHistory(project: Project(name: "Untitled"))
    public private(set) var fileURL: URL?
    public var dirty = false
    /// Saves, autosaves and the disk watch for the open file.
    public let fileSync: FileSyncController
    /// Capability calls and exports, listed by `jobs.status` and cancelled by `jobs.cancel`.
    public let jobs = JobCenter()
    public let engine: any RenderEngine
    public let registry: CommandRegistry
    @ObservationIgnored public weak var host: (any SessionHost)?
    /// The open project's session lock (spec 15 §4); nil with no project, or before the host took it.
    @ObservationIgnored public private(set) var lock: ProjectLock?
    /// Called when a preview proxy was written, so the app's preview picks it up.
    @ObservationIgnored public var onProxyFinished: (@MainActor (URL) -> Void)?
    /// Called when a delivered file's QC was measured, for the app's run panel.
    @ObservationIgnored public var onDeliveredQC: (@MainActor () -> Void)?
    /// Changes when another project replaces this one, so late callbacks of the old one's jobs are dropped.
    @ObservationIgnored public private(set) var generation = UUID()
    /// The running or queued job of each capability, so calls of one capability run one at a time (#507).
    @ObservationIgnored public var capabilityTurns: [String: Task<Void, Never>] = [:]

    // Review state: what the last exports and measurements found, for `review.*`.
    /// The loudness the last normalized export measured (#431); also in the cache (`ReviewMeasurementStore`).
    public var reviewLoudness: ReviewLoudness?
    /// The last export's file and revision (`review.sync --rendered`).
    public var lastRender: (url: URL, revision: Int)?
    /// The last picture measurement (`review.measure`, #432); also in the cache.
    public var reviewPicture: ReviewPicture?
    /// What plugin review checks reported on the last `review.measure` (#451); not saved.
    public var reviewPluginIssues: ReviewPluginIssues?
    /// Stored transcripts of the media the timeline plays, loaded by `review.run` for cuts inside words (P1-E1).
    public var reviewTranscripts: [String: SourceTranscript] = [:]
    /// The issues of each `review.run` this session, by revision (P1-E2); not saved.
    public var reviewRounds: [(revision: Int, issues: [ReviewIssue], project: Project)] = []
    /// The exported files of this session measured (P1-E6), one per preset; not saved.
    public var deliveredQC: [DeliveredFacts] = []

    @ObservationIgnored public lazy var exports = ExportController(jobs: jobs) { [unowned self] in
        ExportPipeline(engine: engine, loudness: host?.capabilities)
    }
    /// Preview proxies for heavy footage, made one at a time.
    @ObservationIgnored public lazy var proxies: ProxyQueue = {
        let queue = ProxyQueue(jobs: jobs)
        queue.onFinished = { [weak self] url in self?.onProxyFinished?(url) }
        return queue
    }()

    public init(engine: any RenderEngine, registry: CommandRegistry, fileSync: FileSyncController = FileSyncController()) {
        self.engine = engine
        self.registry = registry
        self.fileSync = fileSync
    }

    public var project: Project { history.project }
    /// The folder the project file is in.
    public var projectRoot: URL? { fileURL?.deletingLastPathComponent() }
    public var storage: ProjectStorage { fileSync.storage }
    public var conflict: Bool { fileSync.conflict }
    public var saving: Bool { fileSync.saving }

    // MARK: - Switching projects

    /// Shows `project` from `url` (nil: no project) with fresh history, and drops what belonged to the old one:
    /// save state, running jobs and exports, review state. `lock` is the new project's lock; the old one is released
    /// unless it is the same lock.
    public func reset(_ project: Project, url: URL?, lock newLock: ProjectLock?) {
        if lock !== newLock { lock?.release() }
        lock = newLock
        generation = UUID()
        reviewTranscripts = [:]
        reviewRounds = []
        deliveredQC = []
        fileSync.reset()
        exports.reset()
        proxies.cancelAll()
        jobs.cancelAll()
        history = ProjectHistory(project: project)
        fileURL = url
        if let root = projectRoot { exports.restoreReport(projectRoot: root) }
        dirty = false
    }

    /// Replaces history wholesale when a project is opened, recovered or imported.
    public func replaceHistory(_ replacement: ProjectHistory) {
        history = replacement
    }

    /// The lock this session holds on `url`, when it already holds one (reopening the same file keeps it).
    public func heldLock(for url: URL) -> ProjectLock? {
        guard let lock, lock.isHeld, lock.file == ProjectLocks.lockFile(for: url) else { return nil }
        return lock
    }

    /// Releases the session lock, as the host closes.
    public func releaseLock() {
        lock?.release()
        lock = nil
    }

    // MARK: - The edit choke point

    /// The only way an edit enters history. The host checks it first (scope, busy editor, agent edit switch); then
    /// it must not race a file conflict, and it must apply on `baseRevision`. An edit that changes nothing keeps the
    /// revision, adds no undo step and reaches no host hook. `note` (why and evidence) stays with the undo step.
    @discardableResult
    public func commitEdit(
        _ operation: EditOperation, label: String, author: Author = .user, baseRevision: Int? = nil,
        coalescingKey: String? = nil, note: EditNote? = nil
    ) throws -> (revision: Int, changed: Bool) {
        let edit = SessionEdit(
            operation: operation, label: label, author: author, baseRevision: baseRevision,
            coalescingKey: coalescingKey, note: note, project: project)
        let prepared = try host?.prepareEdit(edit) ?? PreparedEdit(operation)
        let before = project
        let changed: Bool
        do {
            try ensureNoConflict(author: author)
            changed = try history.apply(
                prepared.operation, label: label, author: author, baseRevision: baseRevision,
                coalescingKey: coalescingKey, note: note)
        } catch {
            DebugLog.write(
                .edit, "REJECTED edit by \(author) base=\(baseRevision.map(String.init) ?? "-") "
                    + "rev=\(before.revision) op=\(Self.describe(prepared.operation))")
            throw error
        }
        guard changed else {
            DebugLog.write(.edit, "no-op edit by \(author) rev \(before.revision) op=\(Self.describe(prepared.operation))")
            return (project.revision, false)
        }
        dirty = true
        host?.sessionDidCommit(SessionCommit(
            kind: .edit, label: label, author: author, before: before, operation: prepared.operation,
            coalescing: coalescingKey != nil, note: note, context: prepared.context))
        return (project.revision, true)
    }

    @discardableResult
    public func commitUndo(author: Author = .user, baseRevision: Int? = nil) throws -> Int {
        try commitHistoryStep(undo: true, author: author, baseRevision: baseRevision)
    }

    @discardableResult
    public func commitRedo(author: Author = .user, baseRevision: Int? = nil) throws -> Int {
        try commitHistoryStep(undo: false, author: author, baseRevision: baseRevision)
    }

    private func commitHistoryStep(undo: Bool, author: Author, baseRevision: Int?) throws -> Int {
        try ensureNoConflict(author: author)
        if let baseRevision, baseRevision != project.revision {
            throw ProjectError.staleRevision(expected: baseRevision, actual: project.revision)
        }
        let context = try host?.prepareStep(undo: undo, author: author)
        let before = project
        if undo { try history.undo() } else { try history.redo() }
        dirty = true
        host?.sessionDidCommit(SessionCommit(
            kind: undo ? .undo : .redo, label: undo ? "Undo" : "Redo", author: author, before: before,
            operation: nil, coalescing: false, note: nil, context: context))
        return project.revision
    }

    /// What an edit would do, without applying it.
    public func dryRunEdit(_ operation: EditOperation, baseRevision: Int) throws -> JSONValue {
        try TimelineDryRun.evaluate(operation, on: project, baseRevision: baseRevision, transcripts: reviewTranscripts)
    }

    /// A dry run for `author`: refused like the edit would be when the project has a file conflict or the host is
    /// busy.
    public func dryRunEdit(_ operation: EditOperation, author: Author, baseRevision: Int) throws -> JSONValue {
        try ensureNoConflict(author: author)
        try host?.ensureEditable(author: author)
        return try dryRunEdit(operation, baseRevision: baseRevision)
    }

    /// `commitEdit`'s revision, for handlers that only report it.
    @discardableResult
    public func commit(
        _ operation: EditOperation, label: String, author: Author = .user, baseRevision: Int? = nil,
        coalescingKey: String? = nil
    ) throws -> Int {
        try commitEdit(
            operation, label: label, author: author, baseRevision: baseRevision, coalescingKey: coalescingKey
        ).revision
    }

    /// External reloads resolve conflicts themselves; everything else waits until the conflict is resolved.
    public func ensureNoConflict(author: Author) throws {
        guard author == .external || !conflict else {
            throw FileConflictError(String(localized: "Resolve the file conflict before editing."))
        }
    }

    /// An operation's name for the debug log: payloads may hold captions, prompts or plugin settings, so never
    /// user-authored text or values.
    public nonisolated static func describe(_ operation: EditOperation) -> String {
        operation.json.object["op"]?.string ?? "edit"
    }

    // MARK: - Saving

    /// Saves and waits for the write. Returns false when nothing was written (another file was opened meanwhile).
    /// A disk conflict marks the session conflicted and throws the `StorageError`.
    @discardableResult
    public func save() async throws -> Bool {
        guard let fileURL else { throw ProjectError.invalid("The project has not been saved to a folder yet") }
        let value = history
        guard try await fileSync.save(value, to: fileURL) else { return false }
        if project == value.project { dirty = false }
        DebugLog.write(.project, "saved \(fileURL.path) rev=\(value.project.revision)")
        return true
    }

    /// Writes the recovery record for unsaved edits.
    public func autosave() async throws {
        guard let fileURL else { return }
        try await fileSync.autosave(history, at: fileURL, dirty: dirty)
    }

    // MARK: - Headless

    /// Opens the project at `file` for a headless host (spec 15 §2.2): takes the session lock first, so a project
    /// open in the app or another headless host fails with `ProjectLockedError` (`file_conflict`); then loads the
    /// saved project. Autosaved edits are left for the app's next interactive open.
    public static func open(
        _ file: URL, host: any SessionHost, engine: any RenderEngine, registry: CommandRegistry,
        holder: ProjectLockHolder = ProjectLockHolder(host: .headless)
    ) async throws -> ProjectSession {
        let lock = try ProjectStorage.lock(file, holder: holder)
        if !lock.isEnforced { DebugLog.write(.project, "the file system does not lock; \(file.path) is not locked") }
        let session = ProjectSession(engine: engine, registry: registry)
        session.host = host
        do {
            let loaded = try await session.storage.load(file)
            _ = ProjectCache.prepare(projectRoot: file.deletingLastPathComponent())
            session.reset(loaded.history.project, url: file, lock: lock)
            session.replaceHistory(loaded.history)
            session.fileSync.accept(loaded.diskData)
            if let warning = loaded.warning { DebugLog.write(.project, "warning: \(warning)") }
        } catch {
            lock.release()
            throw error
        }
        return session
    }

    /// Registers every command whose handler lives in the session (`CommandCatalog.sessionCommands`). The app calls
    /// it before registering its own handlers; a headless host registers nothing else.
    public func registerCommands(on registry: CommandRegistry) {
        var commands = SessionCommands(session: self, registry: registry)
        registerReadCommands(&commands)
        registerEditCommands(&commands)
        registerCapabilityCommands(&commands)
        registerKnowledgeCommands(&commands)
        registerLibraryReadCommands(&commands)
        registerImportCommands(&commands)
        registerFormatCommands(&commands)
        registerPackagingCommands(&commands)
        assert(
            commands.methods == CommandCatalog.sessionCommands,
            "session handlers and CommandCatalog.sessionCommands differ: "
                + "\(commands.methods.symmetricDifference(CommandCatalog.sessionCommands).sorted())")
    }
}

/// Registers session handlers on a registry and records which, so they can be checked against the catalog.
@MainActor struct SessionCommands {
    typealias Handler = @MainActor (ProjectSession, CommandArguments, Author?) async throws -> JSONValue

    weak var session: ProjectSession?
    let registry: CommandRegistry
    private(set) var methods: Set<String> = []

    init(session: ProjectSession, registry: CommandRegistry) {
        self.session = session
        self.registry = registry
    }

    mutating func handle(_ method: String, _ body: @escaping Handler) {
        methods.insert(method)
        registry.register(method) { [weak session] arguments, author in
            guard let session else { throw RPCFailure(-32000, "Project session closed") }
            return try await body(session, arguments, author)
        }
    }

    /// Edit and privileged commands: the registry has already rejected requests without a session token. A result
    /// object of a command that changed the project carries `changes`, a bounded digest of what changed (P2-G1).
    mutating func handleAuthored(
        _ method: String, _ body: @escaping @MainActor (ProjectSession, CommandArguments, Author) async throws -> JSONValue
    ) {
        handle(method) { session, arguments, author in
            guard let author else { throw RPCFailure(-32001, "A live agent session token is required") }
            let before = session.project
            let result = try await body(session, arguments, author)
            guard case .object(var fields) = result, fields["changes"] == nil,
                session.project.revision != before.revision, session.project["id"] == before["id"]
            else { return result }
            fields["changes"] = ChangeDigest.json(before: before, after: session.project)
            if fields["rev"] == nil { fields["rev"] = .integer(session.project.revision) }
            return .object(fields)
        }
    }
}
