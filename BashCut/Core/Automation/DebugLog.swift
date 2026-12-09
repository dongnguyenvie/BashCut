import Foundation
import OSLog

/// The fixed set of log categories; each is a `Logger` category under subsystem `app.bashcut`.
public enum LogCategory: String, CaseIterable, Sendable {
    case app, ui, project, edit, `import`, export, engine, review, plugins, agent, batch, automation, storage, library, cli, mcp
}

/// Plain-text debug log shared by the app, the `bashcut` CLI and `bashcut-mcp`, so one file shows what a
/// manual test did: `~/Library/Logs/BashCut/debug.log` (rotated to `debug.1.log` at 5 MB). Lines are
/// mirrored privately to the unified log under subsystem `app.bashcut`. Release is off by default;
/// `BASHCUT_DEBUG_LOG=1|0` overrides it, and `BASHCUT_DEBUG_LOG_PATH` selects an isolated destination.
/// `error` and `fault` are the exception: they always reach the unified log, Release included (see below).
public enum DebugLog {
    public static let url: URL = ProcessInfo.processInfo.environment["BASHCUT_DEBUG_LOG_PATH"]
        .map { URL(fileURLWithPath: $0) } ?? FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/BashCut/debug.log")
    /// Off inside test runners so tests never write to the user's log; `BASHCUT_DEBUG_LOG=1` forces it on.
    public static let enabled: Bool = {
        let info = ProcessInfo.processInfo
        switch info.environment["BASHCUT_DEBUG_LOG"] {
        case "0": return false
        case "1": return true
        default:
            #if DEBUG
            return !["swiftpm-testing-helper", "xctest"].contains(info.processName)
                && info.environment["XCTestConfigurationFilePath"] == nil
            #else
            return false
            #endif
        }
    }()

    private static let maximumBytes: UInt64 = 5 * 1024 * 1024
    private static let queue = DispatchQueue(label: "app.bashcut.debug-log")
    private static let writer = DebugLogWriter(url: url, maximumBytes: maximumBytes)
    private static let process = ProcessInfo.processInfo.processName + ":" + String(ProcessInfo.processInfo.processIdentifier)
    private static let timestamp = Date.ISO8601FormatStyle(includingFractionalSeconds: true, timeZone: .current)

    public static func write(_ category: LogCategory, _ message: @autoclosure () -> String) {
        guard enabled else { return }
        let text = message()
        logger(category).debug("\(text, privacy: .private)")
        append(category, text)
    }

    /// A failure that stays in the unified log in every build (`log show --predicate 'subsystem == "app.bashcut"'`).
    /// `event` is a fixed phrase and `item` an id (a job, media or plugin id), both public. The error's type is
    /// public; everything that can hold a path, a name or user text (`detail`, the error's description) is private.
    public static func error(
        _ category: LogCategory, _ event: StaticString, item: String? = nil, error: (any Error)? = nil, detail: String = ""
    ) {
        report(category, event, (item, error, detail), fault: false)
    }

    /// Like `error`, for a state that should never happen (a broken invariant, not a failed request).
    public static func fault(
        _ category: LogCategory, _ event: StaticString, item: String? = nil, error: (any Error)? = nil, detail: String = ""
    ) {
        report(category, event, (item, error, detail), fault: true)
    }

    private static func report(
        _ category: LogCategory, _ event: StaticString, _ fields: (item: String?, error: (any Error)?, detail: String),
        fault: Bool
    ) {
        let (item, error, detail) = fields
        let kind = error.map { String(describing: type(of: $0)) } ?? "-"
        let secret = ([detail, error?.localizedDescription].compactMap { $0 }.filter { !$0.isEmpty }).joined(separator: ": ")
        let name = "\(event)"
        let id = item ?? "-"
        let log = logger(category)
        if fault {
            log.fault("\(name, privacy: .public) item=\(id, privacy: .public) type=\(kind, privacy: .public) \(secret, privacy: .private)")
        } else {
            log.error("\(name, privacy: .public) item=\(id, privacy: .public) type=\(kind, privacy: .public) \(secret, privacy: .private)")
        }
        append(category, "\(fault ? "FAULT" : "ERROR") \(name) item=\(id) type=\(kind) \(secret)")
    }

    private static func logger(_ category: LogCategory) -> Logger {
        Logger(subsystem: "app.bashcut", category: category.rawValue)
    }

    /// The file log stays debug-only.
    private static func append(_ category: LogCategory, _ message: String) {
        guard enabled else { return }
        // One entry per line, so multi-line errors (usage text) stay greppable.
        let text = message.replacingOccurrences(of: "\n", with: " ⏎ ")
        let line = "\(Date().formatted(timestamp)) [\(process)] \(category.rawValue): \(text)\n"
        queue.async { writer.append(line) }
    }

    /// Waits until queued lines are on disk; short-lived processes such as the CLI call it before exiting.
    public static func flush() { queue.sync {} }

}
