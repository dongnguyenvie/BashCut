import BashCutAutomation
import BashCutProject
import BashCutSession
import Foundation

/// `bashcut-headless batch` and `create` (#758, spec 15 §6): batches and new projects with no app and no `--project`.
extension BashCutHeadless {
    /// Answers one `batch.*` request. `run` and `retry` hold until the batch ends; its runs are kept in
    /// `Batch/Runs-headless`, which the app's batch window never shows.
    static func batch(_ options: HeadlessOptions) async -> Int32 {
        let audit = AuditBuffer()
        let settings = SessionSettings.appDefaults().narrowed(noEdits: options.noEdits)
        let batch = HeadlessBatch(
            options: HeadlessBatch.Options(
                settings: settings, author: options.author, allowed: options.allow,
                allowsOverwrite: options.allowOverwrite),
            runs: .user(applicationSupport: applicationSupport),
            presets: .user(applicationSupport: applicationSupport),
            plugins: HeadlessSessionHost.pluginService(settings: settings),
            audit: { event in audit.append(event) })
        DebugLog.write(.automation, "headless \(options.method)")
        let result: JSONValue
        do {
            result = try await batch.handle(options.method, options.params)
        } catch {
            await audit.flush(to: auditURL)
            return report(RPCFailure.from(error, fallbackCode: -32602))
        }
        await audit.flush(to: auditURL)
        let status = emit(result, format: options.format)
        // A run or retry that did not complete every item it ran exits 1, so a script can stop on it.
        guard status == 0, ["batch.run", "batch.retry"].contains(options.method) else { return status }
        let completed = BatchState.completed.rawValue
        let items = result.object["items"]?.array ?? []
        let done = result.object["state"]?.string == completed && items.allSatisfy { $0.object["state"]?.string == completed }
        return done ? 0 : 1
    }

    /// `project.create` as a one-shot: makes the project folder and returns it, without opening it.
    static func create(_ options: HeadlessOptions) async -> Int32 {
        let settings = SessionSettings.appDefaults()
        let result: JSONValue
        do {
            result = try await HeadlessBatchHost.createProject(
                options.params, defaultProjectsFolder: settings.projectsFolder)
        } catch {
            return report(RPCFailure.from(error, fallbackCode: -32602))
        }
        return emit(result, format: options.format)
    }

    private static func emit(_ result: JSONValue, format: String) -> Int32 {
        do {
            try write(result, format: format)
        } catch {
            return report(RPCFailure.from(error))
        }
        return 0
    }
}
