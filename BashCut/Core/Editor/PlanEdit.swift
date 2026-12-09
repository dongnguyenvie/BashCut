import BashCutAutomation
import BashCutProject
import Foundation

/// The project-only parts of the plan commands (`project.set-data`, `plan.check`, `plan.apply`, `plan check --save`):
/// reading the edit list from the arguments or `plan.cut`, merging plan data and shaping results. Nothing here reads
/// files, renders or edits; the document runs these on its project and commits what they return.
public enum PlanEdit {
    /// The value `project.set-data` stores under its key: `value`, or with merge, `value` merged into the stored
    /// object key by key at every depth (null deletes a key), like `patchItems`.
    public static func dataValue(_ key: String, _ arguments: CommandArguments, current: JSONValue?) throws -> JSONValue {
        guard let value = arguments["value"] else { throw RPCFailure(-32602, "Give the \(key) as JSON") }
        if arguments.bool("merge"), case .object = value, case .object? = current {
            return ItemPatch.merge(current, value)
        }
        return value
    }

    /// The undo label of `project.set-data` for `key`.
    public static func dataLabel(_ key: String) -> String {
        key == "brief" ? "Set brief" : key == "plan" ? "Set edit plan" : "Set \(key)"
    }

    /// The list from `cut`, else `plan.cut`, with `patch` merged over it.
    public static func cutValue(_ arguments: CommandArguments, project: Project) throws -> JSONValue? {
        let value = arguments["cut"].flatMap { $0 == .null ? nil : $0 } ?? project["plan"]?.object["cut"]
        guard let value, let patch = arguments["patch"], patch != .null else { return value }
        do { return try PlanCut.patch(value, with: patch) } catch let error as ProjectError { throw RPCFailure.invalid(error) }
    }

    /// Whether the arguments give a list (`cut` or `patch`) rather than reading the stored `plan.cut`.
    public static func givesCut(_ arguments: CommandArguments) -> Bool {
        [arguments["cut"], arguments["patch"]].contains { $0 != nil && $0 != .null }
    }

    /// The list from `cut`, else `plan.cut`, with `patch` merged over it; entries that cannot be read are left out
    /// with an error each (`spec.invalid`), so plan check lists them all at once.
    public static func spec(_ arguments: CommandArguments, project: Project) throws -> PlanCut.Spec {
        let value = try cutValue(arguments, project: project)
        guard let value else {
            throw RPCFailure(-32602, "No edit list: give cut (a JSON file) or set plan.cut", data: .object([
                "remediation": .object(["command": .string("project.set-data"), "hint": .string("plan --merge with {cut: …}")]),
            ]))
        }
        do { return try PlanCut.decodeAll(value) } catch let error as ProjectError { throw RPCFailure.invalid(error) }
    }

    /// The project's review limits with `plan.cut.review` merged over them; nil when the plan sets none.
    public static func review(_ spec: PlanCut.Spec, project: Project) -> [String: JSONValue]? {
        guard let limits = spec.review, !limits.isEmpty else { return nil }
        return (project["review"]?.object ?? [:]).merging(limits) { $1 }
    }

    /// The `plan` object with `cut` set to the given list, for a `setProjectProperties` patch.
    public static func plan(_ project: Project, cut: JSONValue) -> JSONValue {
        var plan = project["plan"]?.object ?? [:]
        plan["cut"] = cut
        return .object(plan)
    }

    /// `plan check --save` (#631): the base revision and the list to keep as plan.cut, or why it cannot be saved.
    /// Only errors a later stage resolves (`PlanCut.stagePending`) may stand.
    public static func saveRequest(
        _ check: PlanCutCheck, _ arguments: CommandArguments, project: Project
    ) throws -> (baseRevision: Int, cut: JSONValue) {
        guard arguments["baseRev"] != nil else {
            throw RPCFailure(-32602, "save needs baseRev (the project revision, or last)")
        }
        let baseRevision = try arguments.int("baseRev")
        guard givesCut(arguments), let cut = try cutValue(arguments, project: project) else {
            throw RPCFailure(-32602, "Nothing to save: give cut or patch (plan.cut is already the stored list)")
        }
        let blockers = PlanCut.saveBlockers(check.problems)
        guard blockers.isEmpty else {
            throw RPCFailure(
                -32602, "The edit list has errors no later stage resolves; fix them (plan check lists them). "
                    + "Only " + PlanCut.stagePending.sorted().joined(separator: " and ") + " may stand when saving",
                data: .object([
                    "problems": .array(blockers.map(\.json)),
                    "remediation": .object(["command": .string("plan.check")]),
                ]))
        }
        return (baseRevision, cut)
    }

    /// The failure of `plan.apply` when the check found errors.
    public static func applyFailure(_ check: PlanCutCheck) -> RPCFailure {
        RPCFailure(-32602, "The edit list has errors; fix them (plan check lists them)", data: .object([
            "problems": .array(check.errors.map(\.json)),
            "remediation": .object(["command": .string("plan.check")]),
        ]))
    }

    /// What an agent reads after a build: the per-clip facts it already had from plan check, the change list, the
    /// item IDs and the sheet's cells cost thousands of tokens on every later turn, so they come only with --full;
    /// a clip's problems, the review and the sheet's image paths stay.
    public static func briefApply(_ json: [String: JSONValue]) -> JSONValue {
        var brief = json.filter { !["clips", "changes", "items", "sheet", "lines", "graphics"].contains($0.key) }
        brief["clips"] = .integer(json["clips"]?.array.count ?? 0)
        for key in ["lines", "graphics"] where !(json[key]?.array ?? []).isEmpty {
            brief[key] = .integer(json[key]?.array.count ?? 0)
        }
        if let sheet = json["sheet"]?.object {
            brief["sheet"] = .array((sheet["sheets"]?.array ?? []).compactMap { $0.object["path"] })
        }
        return .object(brief)
    }

    /// What the build left to fix, without the info rows.
    public static func applyReview(_ check: PlanCutCheck) -> JSONValue {
        .array((check.json.object["review"]?.array ?? []).filter {
            $0.object["severity"]?.string != ReviewSeverity.info.rawValue
        })
    }

    /// The items the list built, each with its entry (linked audio left out).
    public static func builtItems(_ project: Project) -> JSONValue {
        .array(project.tracks.flatMap(\.items)
            .filter { $0.fields[PlanCut.tag] != nil && $0.fields["linkedVideo"] == nil }
            .map { .object(["item": .string($0.id), "entry": $0.fields[PlanCut.tag] ?? .null]) })
    }

    /// The workflow stages `plan.apply` completes, each with its evidence, in log order.
    public static func appliedStages(_ spec: PlanCut.Spec, baseRevision: Int, revision: Int) -> [(stage: String, evidence: [String])] {
        let clips = spec.clips.count, lines = spec.voiceover.count
        let sections = Set(spec.clips.compactMap(\.section) + spec.voiceover.compactMap(\.section)).count
        let made = lines > 0 && clips == 0 ? "\(lines) voiceover lines" : "\(clips) clips"
        var stages: [(stage: String, evidence: [String])] = [
            ("story", ["plan.cut: \(made) in \(sections) sections", "plan check ok at rev \(baseRevision)"]),
            ("rough-cut", ["plan.apply rev \(revision)", made]),
        ]
        if lines > 0 { stages.append(("voiceover", ["plan.apply rev \(revision)", "\(lines) lines"])) }
        if spec.captions != nil { stages.append(("captions", ["plan.apply rev \(revision) captions from plan.cut"])) }
        return stages
    }

    /// `captions`: the built cues; `captionsKept` when they are the ones the timeline already held, because the list
    /// generates the same captions again (hand-grouped cues stay, #628).
    public static func captionCounts(before: Project, after: Project) -> [String: JSONValue] {
        let cues = after.tracks.flatMap(\.items).filter { $0.fields[PlanCut.tag] == .string("captions") }
        var fields: [String: JSONValue] = ["captions": .integer(cues.count)]
        let held = Set(before.tracks.flatMap(\.items).map(\.id))
        if !cues.isEmpty, cues.allSatisfy({ held.contains($0.id) }) { fields["captionsKept"] = .bool(true) }
        return fields
    }

    /// The `sections` rows of plan check: each section marker with its start and length in seconds.
    public static func sections(_ after: Project) -> JSONValue {
        let fps = after.fps.value
        return .array(after.sectionMarkers.enumerated().map { index, marker in
            let end = index + 1 < after.sectionMarkers.count ? after.sectionMarkers[index + 1].at : after.duration
            return .object([
                "id": .string(marker.id), "label": .string(marker.label),
                "at": .number((Double(marker.at) / fps * 100).rounded() / 100),
                "seconds": .number((Double(end - marker.at) / fps * 100).rounded() / 100),
            ])
        })
    }
}

/// What plan check found: the scratch build (nil when it could not be built), every problem and the JSON result.
public struct PlanCutCheck {
    public typealias Built = (planner: LayerPlanner, placements: [PlanCut.Placement], kept: [String], hand: PlanCut.HandReport)

    public var built: Built?
    public var problems: [PlanCut.Problem]
    public var json: JSONValue
    public var errors: [PlanCut.Problem] { problems.filter { $0.severity == "error" } }

    public init(built: Built?, problems: [PlanCut.Problem], json: JSONValue) {
        self.built = built
        self.problems = problems
        self.json = json
    }
}
