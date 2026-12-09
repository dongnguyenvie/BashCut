import Darwin
import Foundation

/// What one `ToolRunner` call returned.
public struct ToolRunResult: Sendable, Equatable {
    public enum Ending: String, Sendable {
        /// The child exited on its own; `status` is its exit status (128 + signal when a signal ended it).
        case exited
        /// The time limit passed and the child's process group was stopped.
        case timedOut
        /// The calling task was cancelled and the child's process group was stopped.
        case cancelled
        /// A stream grew past the output limit and the child's process group was stopped.
        case outputLimit
    }

    public let status: Int32
    public let ending: Ending
    /// Standard output, or standard output and standard error together for a merged run; at most the output limit.
    public let output: Data
    /// Standard error (empty for a merged run); at most the output limit.
    public let error: Data

    public init(status: Int32, ending: Ending, output: Data, error: Data) {
        self.status = status
        self.ending = ending
        self.output = output
        self.error = error
    }

    public var succeeded: Bool { ending == .exited && status == 0 }
    public var outputText: String { String(bytes: output, encoding: .utf8) ?? "" }
    public var errorText: String { String(bytes: error, encoding: .utf8) ?? "" }

    /// For an error message: the end of stderr (stdout when stderr is empty), and why the run stopped when it did
    /// not exit on its own.
    public func failureDetail(limit: Int = 4_000) -> String {
        let text = (error.isEmpty ? outputText : errorText).trimmingCharacters(in: .whitespacesAndNewlines)
        let note: String? = switch ending {
        case .exited: text.isEmpty ? "exited with status \(status)" : nil
        case .timedOut: "timed out"
        case .cancelled: "cancelled"
        case .outputLimit: "output too large"
        }
        return [String(text.suffix(limit)), note].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
    }
}

/// Runs a command-line tool with no input, a time limit and bounded output, for helpers that call `ditto`, `brew`,
/// agent CLIs or a login shell. The child leads its own process group and writes to temporary files, so a full
/// stream can never block it and a background grandchild holding a stream open cannot hold the caller. When the
/// leader exits, a timeout passes, a stream grows past `outputLimit` or the task is cancelled, the whole group is
/// stopped (SIGTERM, then SIGKILL after half a second).
public enum ToolRunner {
    public static let defaultOutputLimit = 8 * 1024 * 1024
    static let pollInterval: UInt32 = 10_000 // microseconds

    /// Waits without holding a cooperative thread. Throws only when the tool cannot be started.
    @concurrent public static func run(
        _ executable: String, _ arguments: [String] = [],
        environment: [String: String] = ProcessInfo.processInfo.environment, directory: URL? = nil,
        timeout: TimeInterval, mergesError: Bool = false, outputLimit: Int = defaultOutputLimit
    ) async throws -> ToolRunResult {
        let run = try Run(
            executable: executable, arguments: arguments, environment: environment, directory: directory,
            timeout: timeout, mergesError: mergesError, outputLimit: outputLimit)
        while true {
            if let status = run.child.reap() {
                run.child.signalGroup(SIGKILL)
                return run.finish(status: status, ending: .exited)
            }
            if let ending = run.stopReason(cancelled: Task.isCancelled) {
                return run.finish(status: await run.child.terminateGroup(), ending: ending)
            }
            do {
                try await Task.sleep(nanoseconds: UInt64(pollInterval) * 1_000)
            } catch {
                continue // Cancelled: the next pass stops the child.
            }
        }
    }

    /// `run` for synchronous callers: blocks the calling thread (never call it on the main actor) until the tool
    /// exits or is stopped. Throws only when the tool cannot be started.
    public static func runBlocking(
        _ executable: String, _ arguments: [String] = [],
        environment: [String: String] = ProcessInfo.processInfo.environment, directory: URL? = nil,
        timeout: TimeInterval, mergesError: Bool = false, outputLimit: Int = defaultOutputLimit
    ) throws -> ToolRunResult {
        let run = try Run(
            executable: executable, arguments: arguments, environment: environment, directory: directory,
            timeout: timeout, mergesError: mergesError, outputLimit: outputLimit)
        while true {
            if let status = run.child.reap() {
                run.child.signalGroup(SIGKILL)
                return run.finish(status: status, ending: .exited)
            }
            if let ending = run.stopReason(cancelled: false) {
                return run.finish(status: run.child.terminateGroupBlocking(), ending: ending)
            }
            usleep(pollInterval)
        }
    }

    /// One started tool and its private output folder, removed by `finish`.
    private struct Run {
        let folder: URL
        let outputURL: URL
        let errorURL: URL?
        let child: ChildProcess
        let deadline: Date
        let outputLimit: Int

        init(
            executable: String, arguments: [String], environment: [String: String], directory: URL?,
            timeout: TimeInterval, mergesError: Bool, outputLimit: Int
        ) throws {
            let manager = FileManager.default
            folder = manager.temporaryDirectory.appendingPathComponent(
                "BashCutToolRuns/" + UUID().uuidString, isDirectory: true)
            try manager.createDirectory(
                at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            outputURL = folder.appendingPathComponent("stdout.log")
            errorURL = mergesError ? nil : folder.appendingPathComponent("stderr.log")
            do {
                child = try ChildProcess.spawn(
                    executable: executable, arguments: arguments, environment: environment,
                    directory: directory?.path,
                    streams: .init(input: "/dev/null", output: outputURL.path, error: errorURL?.path))
            } catch {
                Self.remove(folder)
                throw ProjectError.invalid(
                    "Cannot start \(URL(fileURLWithPath: executable).lastPathComponent): \(error.localizedDescription)")
            }
            deadline = Date().addingTimeInterval(timeout)
            self.outputLimit = outputLimit
        }

        func stopReason(cancelled: Bool) -> ToolRunResult.Ending? {
            if cancelled { return .cancelled }
            if Date() >= deadline { return .timedOut }
            if Self.size(outputURL) > outputLimit || errorURL.map(Self.size) ?? 0 > outputLimit { return .outputLimit }
            return nil
        }

        func finish(status: Int32, ending: ToolRunResult.Ending) -> ToolRunResult {
            defer { Self.remove(folder) }
            return ToolRunResult(
                status: status, ending: ending, output: read(outputURL), error: errorURL.map(read) ?? Data())
        }

        /// The stream's first `outputLimit` bytes; a missing file (the child never wrote) is empty.
        private func read(_ url: URL) -> Data {
            Data((FileManager.default.contents(atPath: url.path) ?? Data()).prefix(outputLimit))
        }

        private static func size(_ url: URL) -> Int {
            var info = stat()
            return stat(url.path, &info) == 0 ? Int(info.st_size) : 0
        }

        /// The run folder holds only this run's logs; one left behind in the temporary folder is harmless.
        private static func remove(_ folder: URL) {
            do { try FileManager.default.removeItem(at: folder) } catch { return }
        }
    }
}
