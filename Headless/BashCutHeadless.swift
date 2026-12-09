import BashCutAutomation
import BashCutEngine
import BashCutProject
import BashCutSession
import BashCutStorage
import Foundation
import os

/// `bashcut-headless` (spec 15 §3.4): hosts one `ProjectSession` without the app. `run` answers one command and
/// exits; `bashcut --offline` forwards every session command but its own pure reads here. `serve` answers requests
/// on a socket until it is told to stop; `bashcut-mcp --headless` starts it. `batch` runs and reads batches with no
/// app (#758) and `create` makes a project folder, neither with `--project`.
@main
@MainActor
enum BashCutHeadless {
    nonisolated static let usage = """
        usage: bashcut-headless run --project PATH [--format json|text] [--author AUTHOR] [--allow METHODS] \
        [--allow-overwrite] [--no-edits] METHOD [PARAMS-JSON]
               bashcut-headless serve --project PATH --socket PATH [--author AUTHOR] [--allow METHODS] \
        [--allow-overwrite] [--no-edits]
               bashcut-headless batch [--format json|text] [--author AUTHOR] [--allow batch.run,batch.retry] \
        [--allow-overwrite] [--no-edits] run|retry|status|cancel|presets [PIPELINE.json | PARAMS-JSON]
               bashcut-headless create PARAMS-JSON
        """

    static func main() async {
        defer { DebugLog.flush() }
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard let mode = arguments.first, HeadlessOptions.Mode(rawValue: mode) != nil else {
            FileHandle.standardError.write(Data((usage + "\n").utf8))
            exit(64)
        }
        let status: Int32
        do {
            let parsed = HeadlessOptions.Mode(rawValue: mode) ?? .run
            let options = try HeadlessOptions(Array(arguments.dropFirst()), mode: parsed)
            switch parsed {
            case .run: status = await run(options)
            case .serve: status = await serve(options)
            case .batch: status = await batch(options)
            case .create: status = await create(options)
            }
        } catch {
            status = report(RPCFailure.from(error, fallbackCode: -32602))
        }
        exit(status)
    }

    /// Opens the project (taking its lock), runs the command, waits for the jobs it started, saves an edit, releases
    /// the lock, prints the result and returns the exit status the CLI would.
    static func run(_ options: HeadlessOptions) async -> Int32 {
        let audit = AuditBuffer()
        let registry = CommandRegistry(host: .headless) { event in audit.append(event) }
        let (session, host): (ProjectSession, HeadlessSessionHost)
        do {
            (session, host) = try await open(options, registry: registry)
        } catch {
            return report(RPCFailure.from(error, fallbackCode: -32602))
        }
        let token = registry.issueToken(author: options.author)
        DebugLog.write(.automation, "headless run \(options.method)")
        let response = await registry.handle(RPCRequest(method: options.method, params: options.params, token: token))
        await finish(session)
        await audit.flush(to: auditURL)
        withExtendedLifetime(host) {}
        if let error = response.error { return report(error) }
        do {
            try write(response.result ?? .null, format: options.format)
        } catch {
            return report(RPCFailure.from(error))
        }
        return CommandCatalog.exitStatus(method: options.method, result: response.result)
    }

    /// Opens the project for `options` (taking its lock) with the app's agent settings, narrowed by the flags, and
    /// registers the session's commands.
    static func open(
        _ options: HeadlessOptions, registry: CommandRegistry, socket: String? = nil
    ) async throws -> (ProjectSession, HeadlessSessionHost) {
        let settings = SessionSettings.appDefaults().narrowed(noEdits: options.noEdits)
        registry.allowsEdits = settings.agentsCanEdit
        let policy = HeadlessPolicy(
            projectRoot: options.project.deletingLastPathComponent(), allowed: options.allow,
            allowsOverwrite: options.allowOverwrite)
        let host = HeadlessSessionHost(
            settings: settings, policy: policy, registry: registry,
            plugins: HeadlessSessionHost.pluginService(settings: settings))
        let session = try await ProjectSession.open(
            options.project, host: host, engine: AVFoundationRenderEngine(), registry: registry,
            holder: ProjectLockHolder(host: .headless, socket: socket))
        host.sendPluginOptions(of: session)
        session.registerCommands(on: registry)
        return (session, host)
    }

    /// A one-shot cannot outlive its jobs: waits for every job, saves what changed and releases the lock.
    static func finish(_ session: ProjectSession) async {
        while session.jobs.jobs.contains(where: \.isActive) {
            do { try await Task.sleep(for: .milliseconds(100)) } catch { break }
        }
        if session.dirty {
            do { _ = try await session.save() } catch {
                DebugLog.error(.automation, "headless save failed", error: error)
                FileHandle.standardError.write(Data("bashcut-headless: save failed: \(error.localizedDescription)\n".utf8))
            }
        }
        session.releaseLock()
    }

    /// The headless audit log, next to the app's `audit.jsonl`. `HOME` decides the home folder, so a process test
    /// with its own `HOME` never writes the user's log.
    static var auditURL: URL {
        applicationSupport.appendingPathComponent("BashCut/audit-headless.jsonl")
    }

    /// `~/Library/Application Support`, from `HOME` like `auditURL`.
    static var applicationSupport: URL {
        let home = ProcessInfo.processInfo.environment["HOME"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent("Library/Application Support", isDirectory: true)
    }

    static func report(_ failure: RPCFailure) -> Int32 {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        do {
            var data = try encoder.encode(failure.typed.payload)
            data.append(10)
            FileHandle.standardError.write(data)
        } catch {
            FileHandle.standardError.write(Data((failure.message + "\n").utf8))
        }
        return failure.exitStatus
    }

    static func write(_ result: JSONValue, format: String) throws {
        if format == "text", let text = result.string {
            FileHandle.standardOutput.write(Data((text + "\n").utf8))
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = isatty(STDOUT_FILENO) == 1
            ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes] : [.sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(result)
        data.append(10)
        FileHandle.standardOutput.write(data)
    }
}

/// The arguments of each mode.
struct HeadlessOptions {
    enum Mode: String { case run, serve, batch, create }

    /// `run` and `serve`: the project; the other modes take none.
    var project: URL
    /// `serve`: the socket to answer on.
    var socket: String?
    /// `--no-edits` turns agent edits off even when the app allows them; a flag never turns them on (spec 15 §3.5).
    var noEdits = false
    var format = "json"
    var author = Author.agent
    /// `--allow METHOD[,…]` (spec 15 §5).
    var allow: Set<String> = []
    var allowOverwrite = false
    var method = ""
    var params: [String: JSONValue] = [:]

    init(_ words: [String], mode: Mode = .run) throws {
        var project: String?
        var positional: [String] = []
        var index = 0
        func value(_ name: String) throws -> String {
            index += 1
            guard index < words.count else { throw RPCFailure(-32602, "\(name) needs a value. \(BashCutHeadless.usage)") }
            return words[index]
        }
        while index < words.count {
            switch words[index] {
            case "--project": project = try value("--project")
            case "--format": format = try value("--format")
            case "--author":
                let name = try value("--author")
                guard let parsed = Author(rawValue: name), parsed != .user else {
                    throw RPCFailure(-32602, "--author is an agent author such as agent, claude or codex; got \(name)")
                }
                author = parsed
            case "--allow": allow.formUnion(try HeadlessPolicy.parseAllow(try value("--allow")))
            case "--allow-overwrite": allowOverwrite = true
            case "--no-edits": noEdits = true
            case "--socket": socket = try value("--socket")
            default: positional.append(words[index])
            }
            index += 1
        }
        if mode == .batch || mode == .create {
            guard project == nil else { throw RPCFailure(-32602, "\(mode.rawValue) takes no --project") }
            self.project = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            try parseProjectless(positional, mode: mode)
            return
        }
        guard let project else { throw RPCFailure(-32602, BashCutHeadless.usage) }
        self.project = try OfflineReads.projectFile(option: project)
        if mode == .serve {
            guard socket != nil, positional.isEmpty else { throw RPCFailure(-32602, BashCutHeadless.usage) }
            return
        }
        guard let method = positional.first, positional.count <= 2 else {
            throw RPCFailure(-32602, BashCutHeadless.usage)
        }
        self.method = method
        if positional.count == 2 { params = try Self.object(positional[1]) }
    }

    /// `batch SUBCOMMAND [PIPELINE.json | PARAMS-JSON]` (`run`, or `batch.run`) and `create PARAMS-JSON`. A pipeline
    /// file of `run` or `presets` becomes `pipeline`, with `base` its folder unless given.
    private mutating func parseProjectless(_ positional: [String], mode: Mode) throws {
        if mode == .create {
            guard positional.count == 1 else { throw RPCFailure(-32602, BashCutHeadless.usage) }
            method = "project.create"
            params = try Self.object(positional[0])
            return
        }
        guard let name = positional.first, positional.count <= 2 else { throw RPCFailure(-32602, BashCutHeadless.usage) }
        method = name.hasPrefix("batch.") ? name : "batch." + name
        guard positional.count == 2 else { return }
        let given = positional[1]
        if given.trimmingCharacters(in: .whitespaces).hasPrefix("{") {
            params = try Self.object(given)
            return
        }
        guard method == "batch.run" || method == "batch.presets" else {
            throw RPCFailure(-32602, "\(method) takes PARAMS-JSON, not a file")
        }
        let file = URL(fileURLWithPath: given).standardizedFileURL
        let data: Data
        do { data = try Data(contentsOf: file) } catch {
            throw RPCFailure(-32602, "Cannot read pipeline \(file.path): \(error.localizedDescription)")
        }
        params = ["pipeline": try JSONDecoder().decode(JSONValue.self, from: data), "base": .string(file.deletingLastPathComponent().path)]
    }

    private static func object(_ text: String) throws -> [String: JSONValue] {
        guard case .object(let object) = try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) else {
            throw RPCFailure(-32602, "PARAMS-JSON must be a JSON object")
        }
        return object
    }
}

/// Audit events kept until the run ends, then appended to the headless audit log in one go, so none is lost at exit.
final class AuditBuffer: Sendable {
    private let events = OSAllocatedUnfairLock<[AuditEvent]>(initialState: [])

    func append(_ event: AuditEvent) {
        events.withLock { $0.append(event) }
    }

    func flush(to url: URL) async {
        let pending = events.withLock { list in
            defer { list = [] }
            return list
        }
        guard !pending.isEmpty else { return }
        let store = AuditStore(url: url)
        for event in pending {
            do { try await store.append(event) } catch {
                DebugLog.error(.automation, "headless audit write failed", error: error)
                return
            }
        }
    }
}
