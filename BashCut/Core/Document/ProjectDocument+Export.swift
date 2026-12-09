import AppKit
import BashCutAutomation
import BashCutEngine
import BashCutInterchange
import BashCutProject
import BashCutServices
import BashCutSession
import Foundation

extension ProjectDocument {
    func exportOTIO() {
        guard fileURL != nil else {
            message = String(localized: "Save the project before exporting")
            return
        }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.init(filenameExtension: "otio")].compactMap { $0 }
        panel.nameFieldStringValue = project.name + ".otio"
        panel.directoryURL = fileURL?.deletingLastPathComponent().appendingPathComponent("render")
        guard let url = ModalCenter.shared.save(panel, name: "export-otio") else { return }
        do {
            try TimelineFormats.write(project, with: OpenTimelineIOExporter(), to: url, allowReplace: true)
            message = String(localized: "OTIO exported")
        } catch { message = error.localizedDescription }
    }

    func exportFCPXML() {
        guard let fileURL else {
            message = String(localized: "Save the project before exporting")
            return
        }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.init(filenameExtension: "fcpxml")].compactMap { $0 }
        panel.nameFieldStringValue = project.name + ".fcpxml"
        panel.directoryURL = fileURL.deletingLastPathComponent().appendingPathComponent("render")
        guard let url = ModalCenter.shared.save(panel, name: "export-fcpxml") else { return }
        do {
            let exporter = FinalCutProXMLExporter(mediaRoot: fileURL.deletingLastPathComponent())
            try TimelineFormats.write(project, with: exporter, to: url, allowReplace: true)
            message = String(localized: "FCPXML exported")
        } catch { message = error.localizedDescription }
    }

    /// The Export sheet: one queued export per checked output (#593), named `name-<preset>` when there are several.
    func startExport(
        name: String, presets: [ExportPreset], directory: URL, includeSubRip: Bool,
        normalizeAudio: Bool = false, withoutRoles: Set<String> = [], runSteps: Bool = false
    ) {
        let export: @MainActor @Sendable () throws -> JSONValue = { [unowned self] in
            .array(try presets.map { preset in
                .string(try startExportAuthorized(
                    name: ExportRequest.outputName(name, preset: preset, among: presets), preset: preset,
                    directory: directory, includeSubRip: includeSubRip, normalizeAudio: normalizeAudio,
                    withoutRoles: withoutRoles))
            })
        }
        // Finalise and export (#634): the plugins' export steps first, then the exports.
        do {
            try runExport(after: runSteps ? exportSteps(for: presets) : [], name: name, author: .user, export)
        } catch {
            message = error.localizedDescription
        }
    }

    /// Validates and queues an export of the project as it is now; returns the job ID.
    @discardableResult
    func startExportAuthorized(
        name: String, preset: ExportPreset, directory: URL, includeSubRip: Bool,
        normalizeAudio: Bool = false, author: Author = .user, videoBitRate: Int? = nil, withoutRoles: Set<String> = []
    ) throws -> String {
        try session.startExportAuthorized(
            name: name, preset: preset, directory: directory, includeSubRip: includeSubRip, normalizeAudio: normalizeAudio,
            author: author, videoBitRate: videoBitRate, withoutRoles: withoutRoles)
    }

    // MARK: Session host

    /// Refuses an export while the preview rebuilds its cache, of video this Mac cannot decode (the export build
    /// refuses it too; checking the preview's build fails the request, not a later job), or a normalized export
    /// without an `audio.loudness` plugin.
    func checkExportable(normalizeAudio: Bool) throws {
        guard !preview.isMaintainingCache else { throw AutomationBusy() }
        if let undecodable = preview.currentBuild?.undecodable, !undecodable.isEmpty {
            throw UndecodableMediaError(undecodable)
        }
        if normalizeAudio {
            plugins.refresh(projectRoot: fileURL?.deletingLastPathComponent())
            guard !plugins.providers(for: "audio.loudness").isEmpty else {
                throw ProjectError.invalid("Install a plugin that provides audio.loudness")
            }
        }
    }

    func exportQueued(_ request: ExportRequest, job: String, queued: Bool, author: Author) {
        ui.showExport = false
        message = queued ? String(localized: "Export queued") : String(localized: "Preparing export…")
        exports.post(ExportNotice(queued ? .queued : .started, name: request.output.lastPathComponent, author: author))
        emitPluginEvent(.exportStarted, [
            "job": .string(job), "output": .string(request.output.path), "preset": .string(request.preset.rawValue),
            "author": .string(author.rawValue),
        ])
    }

    func exportFinished(_ request: ExportRequest, result: Result<ExportOutcome, any Error>, author: Author) {
        if !exports.isRunning { ui.showExportProgress = false }
        let name = request.output.lastPathComponent
        switch result {
        case .success(let outcome):
            emitPluginEvent(.exportFinished, [
                "output": .string(outcome.receipt.url.path), "preset": .string(request.preset.rawValue),
                "rev": .integer(request.source.revision),
            ])
            message = Self.exportCompleteMessage(outcome.receipt)
            // Keep the report for later when more exports are waiting.
            if !exports.isRunning, opensReport(author) { ui.showExportReport = true }
            exports.post(ExportNotice(.finished, name: name, author: author, skippedFrames: outcome.receipt.skippedFrames))
        case .failure(let error) where JobCenter.isCancellation(error):
            message = String(localized: "Export cancelled")
            exports.post(ExportNotice(.cancelled, name: name, author: author))
        case .failure(let error):
            message = error.localizedDescription
            exports.post(ExportNotice(.failed(error.localizedDescription), name: name, author: author))
            emitPluginEvent(.exportFailed, [
                "output": .string(request.output.path), "preset": .string(request.preset.rawValue),
                "error": .string(error.localizedDescription),
            ])
        }
    }

    func sessionDidSave(_ url: URL, revision: Int) {
        message = String(localized: "Project saved")
        emitPluginEvent(.projectSaved, ["path": .string(url.path), "rev": .integer(revision)])
    }

    /// "Export complete", and how many frames lost a layer whose picture was missing when any did.
    static func exportCompleteMessage(_ receipt: ExportReceipt) -> String {
        guard receipt.skippedFrames > 0 else { return String(localized: "Export complete") }
        return String(localized: "Export complete — \(receipt.skippedFrames) frames drawn without a layer")
    }

    /// Only the user's own export opens the report sheet. An agent's export shows the toast (its Report button opens
    /// the sheet) or, during a run, the run panel's result card (#448): the sheet's open animation runs a nested run
    /// loop that holds the main actor and the agent's next call with it (#350).
    /// Not during a batch: each item's export would open the sheet again (the queue shows its files).
    private func opensReport(_ author: Author) -> Bool {
        guard author == .user, batches.active == nil else {
            runPanel.refresh()
            return false
        }
        return true
    }
}
