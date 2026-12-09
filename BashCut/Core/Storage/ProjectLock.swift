import BashCutProject
import Darwin
import Foundation

/// Who holds a project's lock, written into the lock file for messages only (spec 15 §4). The decision is always the
/// kernel's `flock`, never this body.
public struct ProjectLockHolder: Codable, Sendable, Equatable {
    public enum Host: String, Codable, Sendable { case app, headless }
    public enum State: String, Codable, Sendable {
        case open
        /// A headless host stopped serving and waits for its exports to finish (spec 15 §3.3).
        case finishingExports = "finishing-exports"
    }

    public var host: Host
    public var pid: Int32
    public var started: Date
    public var socket: String?
    public var state: State

    public init(host: Host, pid: Int32 = getpid(), started: Date = Date(), socket: String? = nil, state: State = .open) {
        self.host = host
        self.pid = pid
        self.started = started
        self.socket = socket
        self.state = state
    }
}

/// The project is locked by another session.
public struct ProjectLockedError: Error, LocalizedError, Sendable {
    public let file: URL
    /// What the lock file says about its holder; nil when its body could not be read.
    public let holder: ProjectLockHolder?

    public var errorDescription: String? {
        let who = holder.map { "\($0.host == .app ? "the BashCut app" : "a headless BashCut session") (pid \($0.pid))" }
            ?? "another BashCut session"
        let finishing = holder?.state == .finishingExports ? ", which is finishing an export" : ""
        return "\(file.path) is open in \(who)\(finishing); run without --offline/--headless to use the app's session"
    }
}

/// An exclusive `flock` on a project's `session.lock`, held until `release()` or until the process ends (the kernel
/// drops it then, so a crash leaves no stale lock). Not thread-safe; keep it on one actor.
public final class ProjectLock {
    public let file: URL
    public private(set) var holder: ProjectLockHolder
    /// False when the volume does not support `flock` (some network shares): the session runs unlocked and the
    /// expected-disk check in `ProjectStorage.save` is the only guard.
    public let isEnforced: Bool
    private var descriptor: Int32

    init(file: URL, holder: ProjectLockHolder, descriptor: Int32, isEnforced: Bool) {
        self.file = file
        self.holder = holder
        self.descriptor = descriptor
        self.isEnforced = isEnforced
    }

    deinit { if descriptor >= 0 { close(descriptor) } }

    public var isHeld: Bool { descriptor >= 0 }

    /// Rewrites the lock file's body, for example `finishing-exports` while a headless host waits for its exports.
    public func update(_ state: ProjectLockHolder.State) {
        holder.state = state
        guard descriptor >= 0 else { return }
        ProjectLocks.writeBody(holder, to: descriptor)
    }

    /// Drops the lock. The file stays: removing it could race a newcomer that already opened it.
    public func release() {
        guard descriptor >= 0 else { return }
        flock(descriptor, LOCK_UN)
        close(descriptor)
        descriptor = -1
    }
}

/// Taking and probing project locks.
public enum ProjectLocks {
    /// `session.lock` in the project's data folder (`.bashcut/` for `project.bashcut.json`).
    public static func lockFile(for projectFile: URL) -> URL {
        ProjectFiles.dataFolder(for: projectFile).appendingPathComponent("session.lock")
    }

    /// Takes the lock at once or throws `ProjectLockedError`; never waits.
    public static func acquire(_ projectFile: URL, holder: ProjectLockHolder) throws -> ProjectLock {
        let file = lockFile(for: projectFile)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let descriptor = open(file.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        if flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            if code == ENOTSUP || code == EOPNOTSUPP {
                let lock = ProjectLock(file: file, holder: holder, descriptor: descriptor, isEnforced: false)
                writeBody(holder, to: descriptor)
                return lock
            }
            close(descriptor)
            guard code == EWOULDBLOCK else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
            throw ProjectLockedError(file: projectFile, holder: readBody(file))
        }
        writeBody(holder, to: descriptor)
        return ProjectLock(file: file, holder: holder, descriptor: descriptor, isEnforced: true)
    }

    /// What another session's lock on `projectFile` looks like from here.
    public enum Probe: Sendable, Equatable {
        case free
        /// Held by another open file description (another process, or another session in this one); the holder is
        /// nil when the lock file's body could not be read.
        case held(ProjectLockHolder?)
    }

    /// Whether another session holds `projectFile`'s lock, without taking it.
    public static func probe(_ projectFile: URL) -> Probe {
        let file = lockFile(for: projectFile)
        let descriptor = open(file.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return .free }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_SH | LOCK_NB) != 0 else {
            flock(descriptor, LOCK_UN)
            return .free
        }
        return errno == EWOULDBLOCK ? .held(readBody(file)) : .free
    }

    static func writeBody(_ holder: ProjectLockHolder, to descriptor: Int32) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        var data: Data
        do { data = try encoder.encode(holder) } catch { return }
        data.append(10)
        ftruncate(descriptor, 0)
        _ = data.withUnsafeBytes { pwrite(descriptor, $0.baseAddress, $0.count, 0) }
    }

    static func readBody(_ file: URL) -> ProjectLockHolder? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do { return try decoder.decode(ProjectLockHolder.self, from: Data(contentsOf: file)) } catch { return nil }
    }
}
