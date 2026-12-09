import Darwin
import Foundation

/// A process spawned with `posix_spawn` that leads its own process group, so the leader and every helper it starts
/// can be stopped together. Standard streams go to files, never pipes: a child can write any amount without
/// blocking on a reader, and a grandchild that keeps a stream open cannot hold a caller waiting for end of file.
package struct ChildProcess: Sendable {
    package struct SpawnError: Error, LocalizedError, Sendable {
        package let code: Int32
        package var errorDescription: String? { String(cString: strerror(code)) }
    }

    /// File paths for the standard streams. Stderr goes to `error`, or into the stdout file when `error` is nil.
    package struct Streams: Sendable {
        package let input: String
        package let output: String
        package let error: String?

        package init(input: String, output: String, error: String?) {
            self.input = input
            self.output = output
            self.error = error
        }
    }

    package let pid: pid_t

    /// Starts `executable` (an absolute path) with its standard streams on the files in `streams`.
    package static func spawn(
        executable: String, arguments: [String], environment: [String: String], directory: String?,
        streams: Streams
    ) throws(SpawnError) -> ChildProcess {
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, streams.input, O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, streams.output, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        if let error = streams.error {
            posix_spawn_file_actions_addopen(&actions, 2, error, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        } else {
            posix_spawn_file_actions_adddup2(&actions, 1, 2)
        }
        if let directory { posix_spawn_file_actions_addchdir_np(&actions, directory) }
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(
            &attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF))
        posix_spawnattr_setpgroup(&attributes, 0)
        var defaults = sigset_t()
        sigemptyset(&defaults)
        sigaddset(&defaults, SIGPIPE)
        posix_spawnattr_setsigdefault(&attributes, &defaults)

        let argv = [executable] + arguments
        let envp = environment.map { "\($0.key)=\($0.value)" }
        var pid: pid_t = 0
        let result = withCStrings(argv) { argv in
            withCStrings(envp) { envp in
                posix_spawn(&pid, executable, &actions, &attributes, argv, envp)
            }
        }
        guard result == 0 else { throw SpawnError(code: result) }
        return ChildProcess(pid: pid)
    }

    /// Returns the exit status (128 + signal when killed) once the leader has exited, or nil while it still runs.
    package func reap() -> Int32? {
        var status: Int32 = 0
        let result = waitpid(pid, &status, WNOHANG)
        guard result == pid else { return result < 0 ? -1 : nil }
        let signal = status & 0x7f
        return signal == 0 ? (status >> 8) & 0xff : 128 + signal
    }

    package func signalGroup(_ signal: Int32) { _ = Darwin.kill(-pid, signal) }

    /// SIGTERM to the group, half a second's grace, then SIGKILL; returns the leader's status once reaped.
    @discardableResult
    package func terminateGroup() async -> Int32 {
        signalGroup(SIGTERM)
        for _ in 0..<25 {
            if let status = reap() { return killRest(status) }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return killAndWait()
    }

    /// `terminateGroup` for callers that are not async; blocks the calling thread for at most the grace period.
    @discardableResult
    package func terminateGroupBlocking() -> Int32 {
        signalGroup(SIGTERM)
        for _ in 0..<25 {
            if let status = reap() { return killRest(status) }
            usleep(20_000)
        }
        return killAndWait()
    }

    private func killRest(_ status: Int32) -> Int32 {
        signalGroup(SIGKILL)
        return status
    }

    private func killAndWait() -> Int32 {
        signalGroup(SIGKILL)
        var status: Int32 = 0
        guard waitpid(pid, &status, 0) == pid else { return -1 }
        let signal = status & 0x7f
        return signal == 0 ? (status >> 8) & 0xff : 128 + signal
    }
}

package func withCStrings<R>(_ strings: [String], _ body: (UnsafePointer<UnsafeMutablePointer<CChar>?>) -> R) -> R {
    var pointers = strings.map { strdup($0) }
    pointers.append(nil)
    defer { pointers.forEach { free($0) } }
    // Never empty: the nil terminator is always appended.
    return pointers.withUnsafeBufferPointer { buffer in
        guard let base = buffer.baseAddress else { preconditionFailure("argument vector has a terminator") }
        return body(base)
    }
}
