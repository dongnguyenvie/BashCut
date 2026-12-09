import BashCutAutomation
import BashCutProject
import BashCutSession
import BashCutStorage
import Foundation

/// `bashcut-headless serve` (spec 15 §3.3): answers the socket protocol for one project until SIGTERM, SIGINT or
/// SIGHUP arrives or the parent process (the MCP bridge) is gone. Then it stops taking requests, lets running
/// exports finish, cancels other jobs, saves and releases the lock.
extension BashCutHeadless {
    static func serve(_ options: HeadlessOptions) async -> Int32 {
        guard let socket = options.socket else { return report(RPCFailure(-32602, usage)) }
        guard let token = ProcessInfo.processInfo.environment["BASHCUT_SESSION_TOKEN"], token.count >= 32 else {
            return report(RPCFailure(-32602, "serve needs BASHCUT_SESSION_TOKEN (32 characters or more) in its environment"))
        }
        let audit = AuditStore(url: auditURL)
        let registry = CommandRegistry(host: .headless) { event in
            Task {
                do { try await audit.append(event) } catch {
                    DebugLog.error(.automation, "headless audit write failed", error: error)
                }
            }
        }
        let (session, host): (ProjectSession, HeadlessSessionHost)
        do {
            (session, host) = try await open(options, registry: registry, socket: socket)
        } catch {
            return report(RPCFailure.from(error, fallbackCode: -32602))
        }
        registry.accept(token: token, author: options.author)
        let stop = StopSignal()
        let server = UnixRPCServer()
        do {
            try await server.start(path: socket) { request in await respond(request, session: session) }
        } catch {
            session.releaseLock()
            return report(RPCFailure.from(error))
        }
        DebugLog.write(.automation, "headless serving \(options.project.path)")
        await stop.wait()
        DebugLog.write(.automation, "headless stopping")
        await server.stop()
        // The bridge made the socket's folder for this host alone; it is empty once the socket is gone.
        rmdir(URL(fileURLWithPath: socket).deletingLastPathComponent().path)
        await session.shutDown()
        withExtendedLifetime(host) {}
        return 0
    }

    /// Handles one request and saves the project after every command that changed it, so another process (the app,
    /// a later host, the agent reading the file) never sees a stale file.
    static func respond(_ request: RPCRequest, session: ProjectSession) async -> RPCResponse {
        let response = await session.registry.handle(request)
        if session.dirty {
            do { _ = try await session.save() } catch {
                DebugLog.error(.project, "headless save failed", item: request.method, error: error)
                session.host?.notify("save after \(request.method) failed: \(error.localizedDescription)")
            }
        }
        return response
    }
}

/// Waits for SIGTERM, SIGINT or SIGHUP, or for the parent process to go away (`getppid` changes when the parent
/// dies and the process is re-parented).
@MainActor final class StopSignal {
    private var sources: [DispatchSourceSignal] = []
    private var continuation: CheckedContinuation<Void, Never>?
    private var stopped = false
    private var parentWatch: Task<Void, Never>?

    init() {
        for number in [SIGTERM, SIGINT, SIGHUP] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated { self?.fire("signal \(number)") }
            }
            source.resume()
            sources.append(source)
        }
        let parent = getppid()
        guard parent != 1 else { return }
        parentWatch = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                if getppid() != parent {
                    self?.fire("parent \(parent) exited")
                    return
                }
            }
        }
    }

    func wait() async {
        guard !stopped else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    private func fire(_ reason: String) {
        guard !stopped else { return }
        stopped = true
        DebugLog.write(.automation, "headless stop: \(reason)")
        parentWatch?.cancel()
        continuation?.resume()
        continuation = nil
    }
}
