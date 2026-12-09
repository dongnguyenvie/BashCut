import BashCutAutomation
import BashCutEditor
import BashCutEngine
import BashCutProject
import BashCutSession
import Foundation

/// `plan.check` and `plan.apply`: the edit as one list, checked on a scratch copy and built as one undoable edit.
/// The document gathers transcripts, takes, presets and facts and commits; `PlanEdit` holds the checks.
extension ProjectDocument {
    func registerPlanCutCommands() {
        handle("plan.check") { document, arguments, author in
            let spec = try PlanEdit.spec(arguments, project: document.project)
            let check = try await document.checkPlanCut(spec, words: arguments.bool("words"))
            guard arguments.bool("save") else { return check.json }
            return try document.savePlanCut(check, arguments, author: author)
        }
        handleAuthored("plan.apply") { document, arguments, author in
            let spec = try PlanEdit.spec(arguments, project: document.project)
            let baseRevision = try arguments.int("baseRev")
            let check = try await document.checkPlanCut(spec)
            if arguments.bool("dryRun") { return check.json }
            guard check.errors.isEmpty, let built = check.built else { throw PlanEdit.applyFailure(check) }
            var operations = built.planner.operations
            let bed = await document.planMusicBed(spec.music, built: built.planner.project, handLevel: built.hand.keepsMusicLevel)
            operations += bed.operations
            var properties: [String: JSONValue] = [:]
            if PlanEdit.givesCut(arguments), let cut = try PlanEdit.cutValue(arguments, project: document.project) {
                properties["plan"] = PlanEdit.plan(document.project, cut: cut)
            }
            if let review = PlanEdit.review(spec, project: document.project) { properties["review"] = .object(review) }
            if !properties.isEmpty { operations.insert(.setProjectProperties(patch: properties), at: 0) }
            let label = "Apply edit list"
            let result = try document.commitEdit(
                .group(label: label, author: author, ops: operations), label: label, author: author,
                baseRevision: baseRevision, note: try ProjectSession.editNote(arguments))
            var json = check.json.object
            json["rev"] = .integer(result.revision)
            json["music"] = bed.report
            for (stage, evidence) in PlanEdit.appliedStages(spec, baseRevision: baseRevision, revision: result.revision) {
                document.logAutoStage(stage, evidence: evidence, author: author)
            }
            json["changed"] = .bool(result.changed)
            // What the build left to fix, without the info rows: the review run of the new revision.
            json["review"] = PlanEdit.applyReview(check)
            json["items"] = PlanEdit.builtItems(document.project)
            // The storyboard of the new revision in the same call (timeline sheet --cuts --text).
            if arguments.bool("sheet"), !arguments.bool("dryRun") {
                json["sheet"] = try await document.timelineSheet(CommandArguments(["cuts": .bool(true), "text": .bool(true)]))
            }
            return arguments.bool("full") ? .object(json) : PlanEdit.briefApply(json)
        }
    }

    /// The library text presets the titles name (renderer presets need none), and an error for a name that is
    /// neither.
    func planTextPresets(_ spec: PlanCut.Spec) -> ([String: LibraryTextPreset], [PlanCut.Problem]) {
        var presets: [String: LibraryTextPreset] = [:]
        var problems: [PlanCut.Problem] = []
        let catalog = libraryCatalog
        let named = spec.titles.map { ($0.id, $0.preset) } + [("captions", spec.captions?.preset)]
        for (entry, preset) in named {
            guard let name = preset, !TextPreset.all.contains(name), presets[name] == nil else { continue }
            if let item = try? catalog.item(name), item.kind == .textPreset, let look = try? textPreset(item) {
                presets[name] = look
            } else {
                problems.append(PlanCut.Problem(
                    id: "unknown-preset", severity: "error", entry: entry,
                    detail: "No text preset \(name): use \(TextPreset.all.joined(separator: ", ")) or a text-preset ID "
                        + "from library list --kind text-preset"))
            }
        }
        return (presets, problems)
    }

    /// Entries citing fact keys this project has neither as a fact nor as a claim (P3-I4).
    func planFactProblems(_ spec: PlanCut.Spec) -> [PlanCut.Problem] {
        guard !spec.factReferences.isEmpty else { return [] }
        let store = agents.knowledgeStore
        let facts = ((try? store.values(.facts, scope: .project)) ?? []).map(\.key)
        let claims = ((try? store.claims()) ?? []).map(\.key)
        return PlanCut.factProblems(spec, known: Set(facts + claims))
    }

    /// Resolves, builds on a scratch copy and reviews the result; nothing changes.
    func checkPlanCut(_ spec: PlanCut.Spec, words: Bool = false) async throws -> PlanCutCheck {
        var transcripts: [String: SourceTranscript] = [:]
        for mediaID in Set(spec.clips.map(\.media)).sorted() {
            if let stored = try? await storedTranscript(mediaID) { transcripts[mediaID] = stored }
        }
        let (clips, resolveProblems) = PlanCut.resolve(spec, project: project, transcripts: transcripts)
        let takes = await planLineTakes(spec)
        let (textPresets, presetProblems) = planTextPresets(spec)
        var problems = resolveProblems + presetProblems + planFactProblems(spec)
        var result: [String: JSONValue] = ["baseRev": .integer(project.revision)]
        var built: PlanCutCheck.Built?
        // With an entry left out, the build would report what its absence causes; its own error says enough.
        if spec.invalid.isEmpty {
            do {
                built = try PlanCut.build(
                    spec, clips: clips, on: project, textPresets: textPresets, transcripts: transcripts, takes: takes)
            } catch {
                problems.append(PlanCut.Problem(id: "cannot-build", severity: "error", entry: nil, detail: "\(error)"))
            }
        }
        let review = PlanEdit.review(spec, project: project)
        if let built {
            var after = built.planner.project
            if let review { after["review"] = .object(review) }
            let facts = PlanCut.facts(spec, clips: clips, placements: built.placements, on: after)
            problems += facts.problems + PlanEdit.fontProblems(after, contentLanguage: contentLanguage) + PlanEdit.styleProblems(after)
                + PlanCut.transitionProblems(spec, on: after) + PlanCut.focusProblems(spec, on: after)
            let fps = after.fps.value
            result["duration"] = .number((Double(after.duration) / fps * 100).rounded() / 100)
            result["clips"] = .array(facts.clips)
            let lineFacts = PlanEdit.lineFacts(spec, takes: takes, placements: built.placements, on: after, words: words)
            problems += lineFacts.problems
            result.merge(lineFacts.fields) { $1 }
            if !facts.titles.isEmpty {
                result["titles"] = .array(PlanEdit.titleSizes(facts.titles, on: after, context: reviewContext()))
            }
            if spec.captions != nil {
                result.merge(PlanEdit.captionCounts(before: project, after: after)) { $1 }
                problems += PlanEdit.untranscribedProblems(spec, transcripts: transcripts)
            }
            result["sections"] = PlanEdit.sections(after)
            if !built.kept.isEmpty { result["otherItems"] = .integer(built.kept.count) }
            // What the apply keeps of the edits made by hand since the last one, and what it gives back to the list.
            result["handEdits"] = built.hand.isEmpty ? nil : built.hand.json
            result["music"] = spec.music.map(PlanMusicBed.summary)
            // The review of the edit as it would be; picture, loudness and plugin checks belong to a rendered revision.
            var context = reviewContext()
            context.picture = nil
            context.loudness = nil
            context.pluginIssues = nil
            context.delivered = []
            context.transcripts = transcripts
            let review = TimelineReview.run(after, context: context).filter { $0.accepted == nil }
            result["review"] = .array(review.map(\.json))
            problems += [PlanCut.reviewErrorsProblem(review)].compactMap { $0 }
        }
        problems += PlanEdit.reviewProblems(review, built: built?.planner.project, project: project)
        problems += [PlanCut.languageProblem(contentLanguage, heard: transcripts.values.map(\.language))].compactMap { $0 }
        result["problems"] = .array(problems.map(\.json))
        result["ok"] = .bool(!problems.contains { $0.severity == "error" })
        return PlanCutCheck(built: built, problems: problems, json: .object(result))
    }
}
