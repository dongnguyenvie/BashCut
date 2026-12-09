import BashCutAutomation
import BashCutEditor
import BashCutEngine
import BashCutProject
import BashCutStorage
import Foundation

/// `review.packet` (P1-E4, spec 13 §6.2): a folder a fresh critic reviews from without the editor's reasons, one per
/// audit point. `draft` (the default): the plan, what changed since the last review round, the issues with the round
/// diff, cut facts, where words land against cuts, the hook, plan coverage, the checks to judge (the kit's generic
/// ones and the plan's), a contact sheet of the cuts and titles, and what was measured. `strategy`: the brief (with
/// what was inferred), the plan, the checks and what is missing. `process`: the run checklist, the run log and the
/// timeline changes. Rebuilt per revision in the cache.
extension ProjectDocument {
    func reviewPacket(_ arguments: CommandArguments) async throws -> JSONValue {
        guard let root = fileURL?.deletingLastPathComponent() else { throw RPCFailure(-32602, "Save the project first") }
        let point = arguments.optionalString("point") ?? "draft"
        let name = point == "draft" ? "r\(project.revision)" : "r\(project.revision)-\(point)"
        let folder = ProjectCache.url(.reviewPackets, projectRoot: root).appendingPathComponent(name, isDirectory: true)
        switch point {
        case "strategy": return try await strategyPacket(folder)
        case "process": return try processPacket(folder)
        default: return try await draftPacket(folder)
        }
    }

    private func draftPacket(_ folder: URL) async throws -> JSONValue {
        guard project.duration > 0 else { throw RPCFailure(-32602, "The timeline is empty") }
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        await loadReviewTranscripts()
        await restoreReviewMeasurements()
        let issues = reviewIssues()
        let previous = reviewRounds.last { $0.revision != project.revision }
        let (words, wordSource) = await syncWords()
        let notMeasured = ReviewEdit.notMeasured(
            project, picture: reviewPicture, loudness: reviewLoudness, wordSource: wordSource)
        let coverage = TimelineReview.coverage(project, context: reviewContext())
        let files: [(String, JSONValue)] = [
            ("plan.json", ReviewEdit.packetPlan(project)),
            ("checks.json", ReviewEdit.packetChecks(project)),
            ("digest.json", ReviewEdit.packetDigest(project, since: previous)),
            ("issues.json", .object([
                "issues": .array(issues.map(\.json)), "summary": ReviewSummary(issues, coverage: coverage).json,
                "diff": previous.map { ReviewRounds.diff(before: $0.issues, after: issues) } ?? .null,
            ])),
            ("shots.json", ReviewShots.json(project, picture: reviewPicture, summary: true)),
            ("word-landing.json", {
                var sync = ReviewSync.json(project, words: words, kinds: [.cuts, .text]).object
                sync["wordSource"] = .string(wordSource)
                return .object(sync)
            }()),
            ("coverage.json", .object([
                "clips": PlanCoverage.coverage(project), "script": PlanCoverage.scriptCheck(project, words: words),
            ])),
            ("measured.json", ReviewEdit.packetMeasured(
                project, picture: reviewPicture, loudness: reviewLoudness, notMeasured: notMeasured)),
        ]
        var written = try ReviewEdit.writePacketFiles(files, to: folder)
        written += await copySheets(to: folder)
        try ReviewEdit.draftReadme(revision: project.revision)
            .write(to: folder.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        return ReviewEdit.packetResult(
            folder, revision: project.revision, point: "draft", files: written,
            extra: ["notMeasured": .array(notMeasured.map(JSONValue.string))])
    }

    /// The strategy audit's folder (after the story stage): brief, plan, checks and a sheet of the timeline when it
    /// has one; what the critic would need but the project lacks is listed in `missing`.
    private func strategyPacket(_ folder: URL) async throws -> JSONValue {
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var missing = ReviewEdit.strategyMissing(project)
        var written = try ReviewEdit.writePacketFiles(ReviewEdit.strategyFiles(project), to: folder)
        let sheets = project.duration > 0 ? await copySheets(to: folder) : []
        if sheets.isEmpty { missing.append("story sheet (attach one: media frames --sheet of the planned shots)") }
        written += sheets
        try ReviewEdit.strategyReadme(revision: project.revision, missing: missing)
            .write(to: folder.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        return ReviewEdit.packetResult(
            folder, revision: project.revision, point: "strategy", files: written,
            extra: ["missing": .array(missing.map(JSONValue.string))])
    }

    /// The process audit's folder (after export): the derived checklist, the current run's log and the timeline
    /// changes with their reasons.
    private func processPacket(_ folder: URL) throws -> JSONValue {
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let files: [(String, JSONValue)] = [
            ("checklist.json", runChecklist),
            ("run-log.json", runLog?.read() ?? .null),
            ("changes.json", TimelineChanges.json(history: history, limit: 200, isAgent: \.isAgent)),
        ]
        let written = try ReviewEdit.writePacketFiles(files, to: folder)
        try ReviewEdit.processReadme(revision: project.revision)
            .write(to: folder.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        return ReviewEdit.packetResult(folder, revision: project.revision, point: "process", files: written)
    }

    /// A contact sheet at every cut and title, copied in as `sheet-N.png`.
    private func copySheets(to folder: URL) async -> [String] {
        guard let sheet = try? await timelineSheet(CommandArguments(["cuts": .bool(true), "text": .bool(true)])) else { return [] }
        var written: [String] = []
        for (index, entry) in (sheet.object["sheets"]?.array ?? []).enumerated() {
            guard let path = entry.object["path"]?.string else { continue }
            let name = "sheet-\(index + 1).png"
            try? FileManager.default.copyItem(at: URL(fileURLWithPath: path), to: folder.appendingPathComponent(name))
            written.append(name)
        }
        return written
    }
}
