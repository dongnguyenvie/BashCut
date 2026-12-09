import BashCutAutomation
import BashCutProject
import BashCutServices
import BashCutStorage
import Foundation

/// How a headless host closes its session (spec 15 §3.3, §9 decision 3): exports finish, other jobs cancel.
public extension ProjectSession {
    /// Closes the session for a host that stopped taking requests. Running and queued exports finish: the lock's
    /// body says `finishing-exports` until they end, and every export the session ran is written to the run log (a
    /// finished one is also in the export history, which the export controller records). Every other job is
    /// cancelled with a run log line. Then the project is saved when it changed and the lock is released.
    func shutDown(pollInterval: Duration = .milliseconds(100)) async {
        let exportMethods: Set<String> = [ExportQueue.method, ExportStepRunner.method]
        for job in jobs.jobs where job.isActive && !exportMethods.contains(job.method) {
            jobs.cancel(job.id)
            logJob(job.id, method: job.method, state: "cancelled", detail: "the headless session closed")
        }
        let exports = jobs.jobs.filter { exportMethods.contains($0.method) }.map(\.id)
        let exporting = exports.filter { jobs.job($0)?.isActive == true }
        if !exporting.isEmpty {
            lock?.update(.finishingExports)
            DebugLog.write(.export, "headless closing: finishing \(exporting.count) export(s)")
        }
        while exporting.contains(where: { jobs.job($0)?.isActive == true }) {
            do { try await Task.sleep(for: pollInterval) } catch { break }
        }
        for id in exports {
            guard let job = jobs.job(id) else { continue }
            let output = job.result.object["path"] ?? job.detail.map(JSONValue.string)
            logJob(id, method: job.method, state: job.state.rawValue, detail: job.error, output: output)
        }
        if dirty {
            do { _ = try await save() } catch { DebugLog.error(.project, "headless save at close failed", error: error) }
        }
        releaseLock()
    }

    /// A `job` line in the run log, for work that ended because the session closed.
    private func logJob(_ id: String, method: String, state: String, detail: String?, output: JSONValue? = nil) {
        guard let log = runLog else { return }
        var entry: [String: JSONValue] = [
            "kind": .string("job"), "job": .string(id), "method": .string(method), "state": .string(state),
            "host": .string("headless"), "finished": .string(ISO8601DateFormatter().string(from: Date())),
        ]
        entry["error"] = detail.map(JSONValue.string)
        entry["output"] = output
        do { try log.append(entry) } catch { DebugLog.error(.automation, "run log job line not written", error: error) }
    }
}
