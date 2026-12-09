import BashCutAutomation
import BashCutProject
import Foundation

/// Where the bridge sends requests: the running app's socket, or (`--headless PATH`, spec 15 §3.3) a
/// `bashcut-headless serve` host the bridge starts for that project, on a socket in a fresh 0700 folder, with a
/// fresh session token passed in the host's environment.
struct Endpoint: Sendable {
    static let usage = "usage: bashcut-mcp [--headless PROJECT [--allow METHODS] [--allow-overwrite] [--author AUTHOR] [--no-edits]]"

    let socket: String
    let token: String?
    /// The headless host's process ID; nil when the bridge talks to the app.
    let host: Int32?

    var headless: Bool { host != nil }

    /// The commands this endpoint runs: every one for the app, the `.any` ones for a headless host.
    var specs: [CommandSpec] { headless ? CommandCatalog.specs.filter { $0.hosts == .any } : CommandCatalog.specs }

    func call(_ method: String, arguments: Data) throws -> MCPBridgeResponse {
        try MCPBridgeClient.call(method: method, arguments: arguments, token: token, path: socket)
    }

    /// Asks the headless host to stop (SIGTERM); it finishes its exports and exits by itself.
    func stopHost() {
        guard let host else { return }
        kill(host, SIGTERM)
    }

    /// The app's endpoint without arguments; with `--headless`, starts the host and waits until it listens.
    static func start(_ arguments: [String]) throws -> Endpoint {
        guard !arguments.isEmpty else {
            return Endpoint(socket: AutomationPaths.socket, token: AutomationPaths.sessionToken(), host: nil)
        }
        var project: String?
        var forwarded: [String] = []
        var index = 0
        func value(_ name: String) throws -> String {
            index += 1
            guard index < arguments.count else { throw RPCFailure(-32602, "\(name) needs a value. \(usage)") }
            return arguments[index]
        }
        while index < arguments.count {
            switch arguments[index] {
            case "--headless": project = try value("--headless")
            case "--allow", "--author": forwarded += [arguments[index], try value(arguments[index])]
            case "--allow-overwrite", "--no-edits": forwarded.append(arguments[index])
            default: throw RPCFailure(-32602, "Unknown argument \(arguments[index]). \(usage)")
            }
            index += 1
        }
        guard let project else { throw RPCFailure(-32602, usage) }
        return try startHost(project: project, flags: forwarded)
    }

    private static func startHost(project: String, flags: [String]) throws -> Endpoint {
        let me = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).resolvingSymlinksInPath()
        let tool = me.deletingLastPathComponent().appendingPathComponent("bashcut-headless")
        guard FileManager.default.isExecutableFile(atPath: tool.path) else {
            throw RPCFailure(-32000, "--headless needs bashcut-headless next to \(me.path)")
        }
        let folder = try privateFolder()
        let socket = folder.appendingPathComponent("automation.sock").path
        let token = UUID().uuidString + UUID().uuidString
        let process = Process()
        process.executableURL = tool
        process.arguments = ["serve", "--project", project, "--socket", socket] + flags
        var environment = ProcessInfo.processInfo.environment
        environment["BASHCUT_SESSION_TOKEN"] = token
        environment["BASHCUT_SOCKET"] = socket
        process.environment = environment
        // stdout belongs to the MCP protocol; whatever the host prints goes to the bridge's stderr.
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.standardError
        process.standardError = FileHandle.standardError
        try process.run()
        let deadline = Date().addingTimeInterval(30)
        while !FileManager.default.fileExists(atPath: socket) {
            guard process.isRunning else {
                rmdir(folder.path)
                throw RPCFailure(-32000, "bashcut-headless exited with status \(process.terminationStatus) before serving \(project)")
            }
            guard Date() < deadline else {
                process.terminate()
                throw RPCFailure(-32000, "bashcut-headless did not start serving \(project) within 30 seconds")
            }
            usleep(20_000)
        }
        DebugLog.write(.mcp, "headless host \(process.processIdentifier) serving")
        return Endpoint(socket: socket, token: token, host: process.processIdentifier)
    }

    /// A new 0700 folder in the temporary folder, for the host's socket alone.
    private static func privateFolder() throws -> URL {
        var template = Array(
            URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("bashcut-headless-XXXXXX").path.utf8CString)
        guard let made = mkdtemp(&template) else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return URL(fileURLWithPath: String(cString: made), isDirectory: true)
    }
}
