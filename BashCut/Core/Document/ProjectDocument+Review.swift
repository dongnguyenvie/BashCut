import BashCutAgent
import BashCutAutomation
import BashCutEditor
import BashCutEngine
import BashCutPlugin
import BashCutProject
import BashCutServices
import BashCutSession
import Foundation

extension ProjectDocument {
    /// The project's export presets (`output.presets`), known ones only, first one primary.
    var outputPresets: [ExportPreset] { ReviewEdit.outputPresets(project) }

    /// The preset the Export sheet starts with: the project's first output, else the shape's (a UI default the user
    /// sees and changes).
    var primaryExportPreset: ExportPreset { ReviewEdit.primaryPreset(project) }

    /// The preset a loudness measurement uses: the project's first output, else Quick Draft — no platform, so the
    /// target is the project's own (never a guessed platform's).
    var measurePreset: ExportPreset { ReviewEdit.measurePreset(project) }

    /// The platforms of the project's outputs whose zones the viewer's safe-area overlay and the text checks use
    /// (the strictest of each side); nil when no output of the frame's shape is set.
    var layoutPlatform: OutputPlatform? { reviewTargets.layoutPlatform(for: project) }

    var reviewTargets: ReviewTargets { session.reviewTargets }

    /// The review lives in the session (`SessionReview`); these forward to it for the panels and the app's commands.
    func reviewIssues() -> [ReviewIssue] { session.reviewIssues() }

    func reviewContext() -> ReviewContext { session.reviewContext() }

    func loadReviewTranscripts() async { await session.loadReviewTranscripts() }

    func restoreReviewMeasurements() async { await session.restoreReviewMeasurements() }

    func resetReviewMeasurements() { session.resetReviewMeasurements() }

    func startReviewMeasure(author: Author, picture: Bool = true, plugins usePlugins: Bool = true) throws -> JSONValue {
        try session.startReviewMeasure(author: author, picture: picture, plugins: usePlugins)
    }

    func recordReviewLoudness(
        _ measurement: LoudnessMeasurement?, revision: Int, preset: ExportPreset, measured: Project? = nil
    ) {
        session.recordReviewLoudness(measurement, revision: revision, preset: preset, measured: measured)
    }

    var reviewDisabledChecks: Set<String> { session.reviewDisabledChecks }

    /// `review.accept`: keeps an issue with the reason (or drops the acceptance) as one undoable edit. An error can
    /// be kept too when no fix exists (#507-31); it is recorded with its severity and counted as acceptedErrors.
    func acceptReviewIssue(_ arguments: CommandArguments, author: Author) throws -> JSONValue {
        let id = try arguments.string("id")
        let severity = arguments.bool("remove") ? nil : reviewIssues().first { $0.id == id }?.severity
        let accept = try ReviewEdit.accepting(arguments, project: project, author: author, severity: severity)
        let revision = try commit(
            .setProjectProperties(patch: ["review": accept.patch]), label: accept.label, author: author,
            baseRevision: arguments.int("baseRev"))
        return .object(["rev": .integer(revision), "accepted": .object(accept.accepted)])
    }

    /// Whether the Review panel can apply `fix` itself (an edit or an export); other fixes go to the agent.
    func canApply(_ fix: ReviewFix) -> Bool { ReviewEdit.canApply(fix) }

    /// Applies a review fix as the user: edits run as one undoable step, an export fix opens the Export sheet.
    func apply(_ fix: ReviewFix, label: String) {
        do {
            switch fix.command {
            case "timeline.apply":
                let ops = try WireOperations.decode(fix.arguments["ops"] ?? .null, project: project)
                let name = fix.arguments["label"]?.string ?? label
                apply(.group(label: name, author: .user, ops: ops), label: name)
            case "timeline.close-gap":
                _ = try session.closeGap(at: fix.arguments["atFrame"]?.int ?? 0, trackID: fix.arguments["track"]?.string)
            case "export.start":
                ui.showReview = false
                ui.showExport = true
            case "review.measure":
                _ = try startReviewMeasure(author: .user)
            case "project.format":
                var arguments = fix.arguments
                arguments["baseRev"] = .integer(project.revision)
                _ = try formatCommand(CommandArguments(arguments), author: .user)
            default:
                break
            }
        } catch {
            message = error.localizedDescription
        }
    }

    /// The `review.check` providers for `plugins.hooks`, with whether this project runs them.
    func reviewChecksJSON() -> JSONValue {
        let root = fileURL?.deletingLastPathComponent()
        let enabled = Set(plugins.service.reviewCheckProviders(projectRoot: root, disabled: reviewDisabledChecks)
            .map(\.provider.id))
        let disabled = reviewDisabledChecks
        // The catalog itself, not the Plugins sheet's last refresh, so a plugin linked a moment ago is listed.
        return .array(plugins.service.catalog(projectRoot: root).plugins.flatMap { plugin in
            (plugin.manifest.providers ?? []).filter { $0.capability == PluginAPI.reviewCheck }.map { provider in
                .object([
                    "plugin": .string(plugin.id), "provider": .string(provider.id), "name": .string(provider.name),
                    "enabled": .bool(!disabled.contains(plugin.id) && !disabled.contains(provider.id)),
                    "active": .bool(enabled.contains(provider.id)),
                ])
            }
        })
    }
}
