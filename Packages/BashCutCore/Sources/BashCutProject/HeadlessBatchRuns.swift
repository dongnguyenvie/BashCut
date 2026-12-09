import Darwin
import Foundation

/// The batch runs of `bashcut-headless` (#758, spec 15 §6), kept apart from the app's `Runs.json` so they never
/// show in the app's batch window: `~/Library/Application Support/BashCut/Batch/Runs-headless/`. Each run is
/// `<id>.json` (a `BatchRunStore` of that one run), `<id>.lock`, which the process running it holds with `flock`
/// (the kernel drops it when that process ends, so a crash leaves no stale run), and `<id>.cancel`, which
/// `batch cancel` writes and the running process watches for.
public struct HeadlessBatchRuns: Sendable {
    /// Finished runs kept, like the app's history.
    public static let historyLimit = 10
    public let folder: URL

    public init(folder: URL) { self.folder = folder }

    /// The user store under an Application Support folder.
    public static func user(applicationSupport: URL) -> HeadlessBatchRuns {
        HeadlessBatchRuns(folder: applicationSupport.appendingPathComponent("BashCut/Batch/Runs-headless", isDirectory: true))
    }

    public func store(_ id: String) -> BatchRunStore { BatchRunStore(file: file(id, "json")) }

    /// Every kept run, oldest first. A run whose process is gone without finishing comes back interrupted.
    public func runs(now: Date = Date()) -> [BatchRunStatus] {
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        } catch {
            return []
        }
        return files.filter { $0.pathExtension == "json" }.flatMap { url in
            let id = url.deletingPathExtension().lastPathComponent
            return BatchRunStore(file: url).load(now: now, markingInterrupted: !isLive(id))
        }.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
    }

    /// The run `id`, nil when it is not kept.
    public func run(_ id: String, now: Date = Date()) -> BatchRunStatus? {
        store(id).load(now: now, markingInterrupted: !isLive(id)).last { $0.id == id }
    }

    /// Claims run `id` for this process until `release()` or exit; throws when another process runs it.
    public func claim(_ id: String) throws -> Claim {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let descriptor = open(file(id, "lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            throw ProjectError.invalid("Batch \(id) is running in another bashcut-headless process")
        }
        let claim = Claim(descriptor: descriptor)
        try clearCancel(id)
        return claim
    }

    /// Whether a process holds run `id` now.
    public func isLive(_ id: String) -> Bool {
        let descriptor = open(file(id, "lock").path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_SH | LOCK_NB) != 0 else {
            flock(descriptor, LOCK_UN)
            return false
        }
        return errno == EWOULDBLOCK
    }

    /// Asks the process running `id` to cancel it; false when no process runs it.
    @discardableResult
    public func requestCancel(_ id: String) throws -> Bool {
        guard isLive(id) else { return false }
        try Data().write(to: file(id, "cancel"))
        return true
    }

    public func cancelRequested(_ id: String) -> Bool { FileManager.default.fileExists(atPath: file(id, "cancel").path) }

    public func clearCancel(_ id: String) throws {
        let url = file(id, "cancel")
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
    }

    /// Removes the files of finished runs beyond `historyLimit`, oldest first; runs a process holds stay.
    public func prune(now: Date = Date()) throws {
        let finished = runs(now: now).filter { $0.state.isFinished && !isLive($0.id) }
        for run in finished.dropLast(Self.historyLimit) {
            for kind in ["json", "lock", "cancel"] where FileManager.default.fileExists(atPath: file(run.id, kind).path) {
                try FileManager.default.removeItem(at: file(run.id, kind))
            }
        }
    }

    private func file(_ id: String, _ kind: String) -> URL {
        folder.appendingPathComponent(id).appendingPathExtension(kind)
    }

    /// A held run: the `flock` on its lock file.
    public final class Claim {
        private var descriptor: Int32

        init(descriptor: Int32) { self.descriptor = descriptor }

        deinit { release() }

        public func release() {
            guard descriptor >= 0 else { return }
            flock(descriptor, LOCK_UN)
            close(descriptor)
            descriptor = -1
        }
    }
}
