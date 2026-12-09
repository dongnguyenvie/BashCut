import BashCutAutomation
import BashCutEngine
import BashCutPlugins
import BashCutProject
import BashCutServices
import BashCutStorage
import Foundation

/// The batch runner's host with no app (#758, spec 15 §6): each item's project is opened in a `ProjectSession` of
/// its own, which takes the project's lock, so an item whose project is open in the app fails with `file_conflict`
/// and the batch goes on as its `onFailure` says. The previous item's session is closed first: its jobs waited for,
/// its edits saved and its lock released. Steps run through a headless registry, so only commands that run without
/// the app (`hosts: any`) and the batch's own export step can be steps.
@MainActor public final class HeadlessBatchHost: BatchHost {
    public let settings: SessionSettings
    public let author: Author
    public let defaultProjectsFolder: URL
    /// The project session of the item running now; nil between items.
    public private(set) var session: ProjectSession?
    /// Called when the run ends, after the last item's session closed.
    public var onFinished: (@MainActor (BatchRunStatus) -> Void)?
    private let plugins: CapabilityService?
    private let audit: @Sendable (AuditEvent) -> Void
    private let engine: @MainActor () -> any RenderEngine
    private var sessionHost: HeadlessSessionHost?
    private var token: String?
    /// Jobs between items, when no session is open.
    private let idleJobs = JobCenter()

    public init(
        settings: SessionSettings, author: Author, defaultProjectsFolder: URL? = nil, plugins: CapabilityService?,
        audit: @escaping @Sendable (AuditEvent) -> Void = { _ in },
        engine: @escaping @MainActor () -> any RenderEngine = { AVFoundationRenderEngine() }
    ) {
        self.settings = settings
        self.author = author
        self.defaultProjectsFolder = defaultProjectsFolder ?? settings.projectsFolder ?? SettingsModel.standardProjectsFolder
        self.plugins = plugins
        self.audit = audit
        self.engine = engine
    }

    public var jobs: JobCenter { session?.jobs ?? idleJobs }
    public var openProjectFile: URL? { session?.fileURL }
    public var projectRevision: Int? { session?.project.revision }
    public var firstMediaID: String? { session?.project.media.first?.id }

    /// `project.create`, `project.open` and `project.save` switch or save the item's session here; every other
    /// command runs in that session's registry, as the batch's author.
    public func invoke(_ method: String, _ params: [String: JSONValue]) async throws -> JSONValue {
        switch method {
        case "project.create": return try await create(params)
        case "project.open": return try await open(params)
        case "project.save":
            guard let session else { throw RPCFailure(-32602, "No project is open") }
            _ = try await session.save()
            return result(session)
        default:
            guard let session, let token else { throw RPCFailure(-32602, "No project is open") }
            let response = await session.registry.handle(
                RPCRequest(id: .string(UUID().uuidString), method: method, params: params, token: token))
            if let error = response.error { throw error }
            return response.result ?? .null
        }
    }

    /// Plugin actions run through the app's plugin hooks, which do not run headless (spec 15 §8).
    public func isPluginAction(_ id: String) -> Bool { false }

    public func startBatchExport(preset: String, name: String, options: [String: JSONValue], replacing: Bool) throws
        -> (job: String, file: URL)
    {
        guard let session else { throw RPCFailure(-32602, "No project is open") }
        return try session.startBatchExport(preset: preset, fileName: name, options: options, author: author, replacing: replacing)
    }

    public func runFinished(_ run: BatchRunStatus) {
        Task { [weak self] in
            await self?.close()
            self?.onFinished?(run)
        }
    }

    /// Waits for the open session's jobs, saves what changed and releases its lock.
    public func close() async {
        guard let session else { return }
        while session.jobs.jobs.contains(where: \.isActive) {
            do { try await Task.sleep(for: .milliseconds(100)) } catch { break }
        }
        if session.dirty {
            do { _ = try await session.save() } catch {
                DebugLog.error(.batch, "headless batch save failed", error: error)
            }
        }
        if let token { session.registry.revoke(token) }
        session.releaseLock()
        self.session = nil
        sessionHost = nil
        token = nil
    }

    // MARK: Items

    private func create(_ params: [String: JSONValue]) async throws -> JSONValue {
        let arguments = try Self.creation(params)
        let (setup, parent, footage, _) = try ProjectSession.projectCreation(arguments, defaultFolder: defaultProjectsFolder)
        await close()
        let created = try await ProjectSession.createProject(
            setup, in: parent, footage: footage, defaultFolder: defaultProjectsFolder)
        DebugLog.write(.batch, "headless batch created \(created.url.path)")
        return result(try await openSession(created.url))
    }

    /// `bashcut-headless create`: makes the project folder as `project.create` does, without opening it, and returns
    /// `{project, rev}`. `defaultProjectsFolder` nil uses the app's projects folder.
    public static func createProject(_ params: [String: JSONValue], defaultProjectsFolder: URL?) async throws -> JSONValue {
        let folder = defaultProjectsFolder ?? SettingsModel.standardProjectsFolder
        let (setup, parent, footage, _) = try ProjectSession.projectCreation(try creation(params), defaultFolder: folder)
        let created = try await ProjectSession.createProject(setup, in: parent, footage: footage, defaultFolder: folder)
        DebugLog.write(.project, "headless created \(created.url.path)")
        return .object(["project": .string(created.url.path), "rev": .integer(created.project.revision)])
    }

    /// `project.create`'s arguments checked against its spec, refusing what only the app's handler does.
    private static func creation(_ params: [String: JSONValue]) throws -> CommandArguments {
        let arguments = CommandArguments(try validated("project.create", params))
        try refuseAppOnlyCreation(arguments)
        return arguments
    }

    private func open(_ params: [String: JSONValue]) async throws -> JSONValue {
        let arguments = CommandArguments(try Self.validated("project.open", params))
        let path = try arguments.string("path")
        guard path.hasPrefix("/"), let file = ProjectStorage.projectFile(for: URL(fileURLWithPath: path)) else {
            throw RPCFailure(-32602, "No project at \(path)")
        }
        await close()
        return result(try await openSession(file))
    }

    private func openSession(_ file: URL) async throws -> ProjectSession {
        let registry = CommandRegistry(host: .headless, audit: audit)
        registry.allowsEdits = settings.agentsCanEdit
        let host = HeadlessSessionHost(
            settings: settings, policy: HeadlessPolicy(projectRoot: file.deletingLastPathComponent()), registry: registry,
            plugins: plugins)
        let opened = try await ProjectSession.open(file, host: host, engine: engine(), registry: registry)
        host.sendPluginOptions(of: opened)
        opened.registerCommands(on: registry)
        session = opened
        sessionHost = host
        token = registry.issueToken(author: author)
        return opened
    }

    private func result(_ session: ProjectSession) -> JSONValue {
        .object(["project": session.fileURL.map { .string($0.path) } ?? .null, "rev": .integer(session.project.revision)])
    }

    /// `params` checked against `method`'s spec, as the registry would before its handler.
    static func validated(_ method: String, _ params: [String: JSONValue]) throws -> [String: JSONValue] {
        guard let spec = CommandCatalog.spec(named: method) else { throw RPCFailure(-32601, "Unknown method \(method)") }
        return try spec.validate(params)
    }

    /// A brand kit (the app's library) and importing footage with transcription and analysis jobs are made only by
    /// the app's `project.create`.
    static func refuseAppOnlyCreation(_ arguments: CommandArguments) throws {
        if arguments.optionalString("brand") != nil {
            throw RPCFailure(-32602, "brand is applied only by the BashCut app; leave it out of a headless project create")
        }
        if arguments.bool("importFootage") {
            throw RPCFailure(
                -32602, "importFootage runs only in the BashCut app; create the project, then media import the footage")
        }
    }
}
