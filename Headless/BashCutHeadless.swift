import BashCutAutomation
import BashCutEngine
import BashCutProject
import BashCutSession
import BashCutStorage
import Foundation
import os

/// `bashcut-headless` (spec 15 §3.4): hosts one `ProjectSession` without the app. `run` answers one command and
/// exits; `bashcut --offline` forwards every session command but its own pure reads here.
@main
@MainActor
enum BashCutHeadless {
    nonisolated static let usage = "usage: bashcut-headless run --project PATH [--format json|text] [--author AUTHOR] [--allow METHODS] [--allow-overwrite] METHOD [PARAMS-JSON]"

    static func main() async {
        defer { DebugLog.flush() }
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard arguments.first == "run" else {
            FileHandle.standardError.write(Data((usage + "\n").utf8))
            exit(64)
        }
        let status: Int32
        do {
            let options = try RunOptions(Array(arguments.dropFirst()))
            status = await run(options)
        } catch {
            status = report(RPCFailure.from(error, fallbackCode: -32602))
        }
        exit(status)
    }

    /// Opens the project (taking its lock), runs the command, waits for the jobs it started, saves an edit, releases
    /// the lock, prints the result and returns the exit status the CLI would.
    static func run(_ options: RunOptions) async -> Int32 {
        let audit = AuditBuffer()
        let registry = CommandRegistry(host: .headless) { event in audit.append(event) }
        let settings = SessionSettings.appDefaults()
        registry.allowsEdits = settings.agentsCanEdit
        let policy = HeadlessPolicy(
            projectRoot: options.project.deletingLastPathComponent(), allowed: options.allow,
            allowsOverwrite: options.allowOverwrite)
        let host = HeadlessSessionHost(
            settings: settings, policy: policy, registry: registry,
            plugins: HeadlessSessionHost.pluginService(settings: settings))
        let session: ProjectSession
        do {
            session = try await ProjectSession.open(
                options.project, host: host, engine: AVFoundationRenderEngine(), registry: registry)
        } catch {
            return report(RPCFailure.from(error, fallbackCode: -32602))
        }
        host.sendPluginOptions(of: session)
        session.registerCommands(on: registry)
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

    /// The headless audit log, next to the app's `audit.jsonl`.
    static var auditURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/BashCut/audit-headless.jsonl")
    }

    private static func report(_ failure: RPCFailure) -> Int32 {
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

    private static func write(_ result: JSONValue, format: String) throws {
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

/// `run`'s arguments.
struct RunOptions {
    var project: URL
    var format = "json"
    var author = Author.agent
    /// `--allow METHOD[,…]` (spec 15 §5).
    var allow: Set<String> = []
    var allowOverwrite = false
    var method: String
    var params: [String: JSONValue] = [:]

    init(_ words: [String]) throws {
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
            default: positional.append(words[index])
            }
            index += 1
        }
        guard let project, let method = positional.first, positional.count <= 2 else {
            throw RPCFailure(-32602, BashCutHeadless.usage)
        }
        self.project = try OfflineReads.projectFile(option: project)
        self.method = method
        if positional.count == 2 {
            guard case .object(let object) = try JSONDecoder().decode(JSONValue.self, from: Data(positional[1].utf8)) else {
                throw RPCFailure(-32602, "PARAMS-JSON must be a JSON object")
            }
            params = object
        }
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
