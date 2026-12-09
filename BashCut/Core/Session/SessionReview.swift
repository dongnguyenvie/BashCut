import BashCutAutomation
import BashCutEditor
import BashCutEngine
import BashCutPlugin
import BashCutPlugins
import BashCutProject
import BashCutServices
import Foundation

/// The review both hosts run (spec 15 §7.1 step 3): the issues with what the session measured, rounds, verify and the
/// measure job. What needs the app's still renderer (text contrast, proof windows) comes from the host, and a
/// headless host goes without it.
extension ProjectSession {
    public var reviewTargets: ReviewTargets { ReviewEdit.targets(project) }

    /// Plugin and provider IDs whose review checks this project turns off (`review.disabledChecks`).
    public var reviewDisabledChecks: Set<String> { ReviewEdit.disabledChecks(project) }

    /// The plugin `review.check` providers this project runs.
    func reviewCheckProviders() -> [ResolvedPluginProvider] {
        guard let service = host?.capabilities else { return [] }
        return service.reviewCheckProviders(projectRoot: projectRoot, disabled: reviewDisabledChecks)
    }

    /// The review the panel, the export sheet and `review.run` show: installed fonts, the text presets' defaults,
    /// the last loudness and picture measurements of this session, the output platforms and the project's review
    /// profile.
    public func reviewIssues() -> [ReviewIssue] { TimelineReview.run(project, context: reviewContext()) }

    /// What the review and `review.layout` know beyond the project: fonts, preset defaults, the renderer's text
    /// layout (#465), the last measurements and the targets.
    public func reviewContext() -> ReviewContext {
        var context = ReviewContext(
            fontAvailable: ProjectFonts.isAvailable,
            textDefaults: { preset in
                let defaults = TextPresetStyle.defaults(preset)
                return (defaults["size"] ?? 0.055, defaults["positionY"] ?? 0.18)
            },
            textLayout: { item, width, height in TextPresetStyle.layout(item, size: CGSize(width: width, height: height)) },
            loudness: reviewLoudness, picture: reviewPicture, pluginIssues: reviewPluginIssues, targets: reviewTargets)
        let used = Set(project.tracks.flatMap(\.items).compactMap(\.mediaID))
        context.transcripts = reviewTranscripts.filter { used.contains($0.key) }
        context.missingGlyphs = ProjectFonts.missingGlyphs
        context.delivered = deliveredQC
        context.mediaKeys = sourceMediaKeys()
        context.claims = knowledgeClaims()
        context.subjects = reviewSubjects()
        return context
    }

    /// Loads the stored transcripts of the media on the timeline for the review.
    public func loadReviewTranscripts() async {
        let used = Set(project.tracks.flatMap(\.items).compactMap(\.mediaID))
        var loaded: [String: SourceTranscript] = [:]
        for mediaID in used.sorted() {
            do {
                if let stored = try await storedTranscript(mediaID) { loaded[mediaID] = stored }
            } catch {
                DebugLog.write(.review, "transcript of \(mediaID) not loaded: \(error.localizedDescription)")
            }
        }
        reviewTranscripts = loaded
    }

    /// `review.run`: the issues with the session's transcripts loaded, kept as a round; with `sinceRev`, what the
    /// round fixed, added and left against the review of that revision (P1-E2).
    public func runReview(_ arguments: CommandArguments, author: Author = .user) async throws -> JSONValue {
        let measured = arguments.bool("measure") ? try await measureForReview(author: author) : nil
        let result = try await reviewResult(arguments, author: author)
        guard let measured, case .object(var object) = result else { return result }
        object["measured"] = measured
        return .object(object)
    }

    /// `review run --measure`: measures this revision when it was not (or waits for a measure already running),
    /// up to `UnixRPCClient`'s allowance for the call.
    func measureForReview(author: Author) async throws -> JSONValue? {
        guard project.duration > 0 else { return nil }
        await restoreReviewMeasurements()
        let running = jobs.jobs.first { $0.method == "review.measure" && $0.isActive }
        guard running != nil || reviewPicture?.revision != project.revision else { return nil }
        let id: String
        if let running { id = running.id } else {
            guard let started = try startReviewMeasure(author: author).object["job"]?.string else { return nil }
            id = started
        }
        let waited = try await waitForJobs([id], seconds: 100).object
        return .object(["job": .string(id), "timedOut": waited["timedOut"] ?? .bool(false)])
    }

    private func reviewResult(_ arguments: CommandArguments, author: Author) async throws -> JSONValue {
        await loadReviewTranscripts()
        await restoreReviewMeasurements()
        let all = reviewIssues()
        let previous = try ReviewEdit.previousRound(arguments, rounds: reviewRounds)
        // One round per revision, holding its latest review (after a measure, say).
        reviewRounds = ReviewEdit.adding((project.revision, all, project), to: reviewRounds)
        let range = try ReviewEdit.range(arguments)
        let (inRange, issues, hidden) = ReviewEdit.listed(all, arguments, range: range)
        let list = JSONValue.array(issues.map(\.json))
        guard arguments.bool("summary") || previous != nil else { return list }
        let checks = TimelineReview.coverage(project, context: reviewContext())
        let summary = ReviewSummary(inRange, coverage: checks)
        // A range is a look at one part (a quick edit's check), not the review stage of the whole edit.
        if summary.status == .pass, range == nil {
            logAutoStage("review", evidence: ["review run rev \(project.revision): pass"], author: author)
        }
        var result: [String: JSONValue] = [
            "issues": list, "summary": summary.json, "rev": .integer(project.revision),
            "round": .integer(reviewRounds.count), "checks": checks,
        ]
        if !hidden.isEmpty { result["acceptedHidden"] = .array(hidden.map(JSONValue.string)) }
        // A pass is not the review stage while the plan's required stages are open: say which.
        let pending = WorkflowChecklist.pendingRequiredStages(project, entries: runLog?.entries() ?? [])
        if !pending.isEmpty { result["stagesPending"] = .array(pending) }
        if let range { result["range"] = .object(["from": .integer(range.lowerBound), "to": .integer(range.upperBound)]) }
        if let previous {
            var diff = ReviewRounds.diff(before: previous.issues, after: all).object
            diff["sinceRev"] = .integer(previous.revision)
            result["diff"] = .object(diff)
        }
        return .object(result)
    }

    /// `review.verify` (P1-E3): the issue as the last review of an earlier revision saw it, measured again now over
    /// its own range (picture issues re-sample just that range; the rest re-run on the current project), with a still
    /// window around it as proof when the host renders stills.
    public func verifyReviewIssue(_ arguments: CommandArguments) async throws -> JSONValue {
        let id = try arguments.string("id")
        if id == "all" || id.contains(",") { return try await verifyReviewIssues(id) }
        let before = try ReviewEdit.before(id, rounds: reviewRounds, revision: project.revision)
        await loadReviewTranscripts()
        await restoreReviewMeasurements()
        var context = reviewContext()
        let range = ReviewEdit.verifyRange([before.issue], project: project) ?? 0..<0
        if ReviewEdit.isPicture(id), let root = projectRoot, !range.isEmpty {
            let snapshot = try await engine.build(project, root: root, workspace: workspace, purpose: .preview)
            context.picture = try await PictureSampler.measure(snapshot, project: project, range: range)
        }
        let now = TimelineReview.run(project, context: context)
        var result = ReviewEdit.verifyResult(id, before: before, now: now, range: range, revision: project.revision)
        if project.duration > 0, !range.isEmpty {
            let center = min(project.duration - 1, (range.lowerBound + range.upperBound) / 2)
            let path = await host?.reviewWindow(
                frame: center, span: max(2, min(30, range.count / 2)), step: max(1, range.count / 12))
            result["window"] = path.map(JSONValue.string) ?? .null
        }
        return .object(result)
    }

    /// `review.verify all` or `ID1,ID2,…`: every listed issue (all: the errors and warnings of the last review of an
    /// earlier revision) against one review of now, picture issues re-sampled once over the span they cover. A row
    /// per issue with fixed or persisting; the still window only for what persists.
    func verifyReviewIssues(_ list: String) async throws -> JSONValue {
        let earlier = ReviewEdit.earlier(reviewRounds, revision: project.revision)
        let befores = try ReviewEdit.verifyIDs(list, earlier: earlier).map { id in
            (id: id, before: try ReviewEdit.before(id, rounds: reviewRounds, revision: project.revision))
        }
        await loadReviewTranscripts()
        await restoreReviewMeasurements()
        var context = reviewContext()
        let margin = Int(project.fps.value.rounded())
        let picture = befores.filter { ReviewEdit.isPicture($0.id) }.map(\.before.issue)
        if let range = ReviewEdit.verifyRange(picture, project: project), !range.isEmpty, let root = projectRoot {
            let snapshot = try await engine.build(project, root: root, workspace: workspace, purpose: .preview)
            context.picture = try await PictureSampler.measure(snapshot, project: project, range: range)
        }
        let now = TimelineReview.run(project, context: context)
        var rows: [[String: JSONValue]] = []
        for item in befores {
            let after = now.first { $0.id == item.id }
            var row = ReviewEdit.verifyRow(item.id, beforeRevision: item.before.revision, after: after)
            if let after {
                let center = min(max(0, project.duration - 1), after.frame)
                let path = await host?.reviewWindow(frame: center, span: margin, step: max(1, margin / 6))
                row["window"] = path.map(JSONValue.string) ?? .null
            }
            rows.append(row)
        }
        return ReviewEdit.verifySummary(rows, now: now, earlier: earlier, revision: project.revision)
    }

    /// The measured part of the review, as a job: renders the timeline small (proxies allowed) for the picture checks
    /// and runs every enabled plugin `review.check` side by side, and keeps both for this revision. The job's result
    /// has the sample count, the plugin checks that ran and the issues they and the picture checks now find.
    public func startReviewMeasure(author: Author, picture: Bool = true, plugins usePlugins: Bool = true) throws -> JSONValue {
        guard let root = projectRoot else { throw RPCFailure(-32602, "Open a saved project first") }
        guard project.duration > 0 else { throw RPCFailure(-32602, "The timeline is empty") }
        if let running = jobs.jobs.first(where: { $0.method == "review.measure" && $0.isActive }) {
            return .object(["job": .string(running.id), "state": .string("running")])
        }
        let project = project
        let engine = engine
        let workspace = self.workspace
        let service = host?.capabilities
        let checks = usePlugins ? reviewCheckProviders() : []
        let id = jobs.start("review.measure", author: author, work: { [weak self] _ in
            async let pluginIssues = service?.runReviewChecks(checks, project: project, projectRoot: root) ?? []
            var measured: ReviewPicture?
            if picture {
                let snapshot = try await engine.build(project, root: root, workspace: workspace, purpose: .preview)
                measured = try await PictureSampler.measure(snapshot, project: project)
            }
            let reported = await pluginIssues
            guard let self else { throw CancellationError() }
            if var picture = measured {
                if self.project.revision == project.revision { picture.textContrast = try await self.measureTextContrast() }
                measured = picture
                self.reviewPicture = picture
                self.storeReviewMeasurement(picture: picture, of: project)
            }
            if usePlugins {
                self.reviewPluginIssues = ReviewPluginIssues(revision: project.revision, issues: reported)
                // Kept for the next session only when every check ran: a failed or timed-out one runs again then.
                if !checks.isEmpty, !reported.contains(where: { $0.id.hasSuffix(":failed") }) {
                    self.storeReviewMeasurement(pluginIssues: reported, of: project)
                }
            }
            let found = self.reviewIssues().filter { issue in
                issue.source != nil || ReviewEdit.isPicture(issue.id)
            }
            return .object([
                "revision": .integer(project.revision), "samples": .integer(measured?.samples.count ?? 0),
                // Hard cuts measured: touching clips on Main with no transition (export status cuts counts every
                // join, #508-34).
                "hardCuts": .integer(measured?.cuts.count ?? 0),
                "pluginChecks": .array(checks.map { .object(["plugin": .string($0.plugin.id), "provider": .string($0.provider.id)]) }),
                "issues": .array(found.map(\.json)), "current": .bool(project.revision == self.project.revision),
            ])
        }, finished: { [weak self] outcome in
            guard case .failure(let error) = outcome, !JobCenter.isCancellation(error) else { return }
            self?.host?.notify("review.measure: " + error.localizedDescription)
        })
        return .object(["job": .string(id), "state": .string("running")])
    }

    /// Contrast of the text on screen against the picture behind it: every title, and at most eight captions spread
    /// over the edit (they share one look). Empty when the host cannot render stills.
    func measureTextContrast() async throws -> [String: ReviewPicture.TextContrast] {
        let layout = ReviewLayout.json(project, context: reviewContext(), frame: nil, range: nil, words: nil)
        let picked = ReviewEdit.contrastRows(layout)
        guard !picked.isEmpty, let measured = try await host?.textContrast(picked) else { return [:] }
        return ReviewEdit.contrasts(measured)
    }

    /// Keeps the loudness a finished export measured, for the revision it now describes.
    public func recordReviewLoudness(
        _ measurement: LoudnessMeasurement?, revision: Int, preset: ExportPreset, measured: Project? = nil
    ) {
        guard let measurement else { return }
        let target = project.loudnessTarget(preset: preset.argument, platform: preset.platform)
        let loudness = ReviewLoudness(
            revision: revision, integratedLUFS: measurement.integratedLUFS, truePeakDbTP: measurement.truePeakDbTP,
            loudnessRangeLU: measurement.loudnessRangeLU, targetLUFS: target.lufs, maxTruePeakDbTP: target.truePeak,
            preset: preset.argument)
        reviewLoudness = loudness
        if let measured { storeReviewMeasurement(loudness: loudness, of: measured) }
    }
}
