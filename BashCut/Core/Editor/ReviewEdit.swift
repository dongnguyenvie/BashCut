import BashCutAutomation
import BashCutEngine
import BashCutProject
import Foundation

/// The project-only parts of the review commands (`review.run`, `review.verify`, `review.accept`, `review.sync`,
/// `platforms.get`, `review.compare`): the outputs a review is made against, reading the arguments, filtering and
/// shaping the issues and building the accept edit. Measuring, rendering and the session's rounds stay with the
/// document, which passes them in.
public enum ReviewEdit {
    /// One `review.run` of a revision: its issues and the project they were found in.
    public typealias Round = (revision: Int, issues: [ReviewIssue], project: Project)

    /// The project's export presets (`output.presets`), known ones only, first one primary.
    public static func outputPresets(_ project: Project) -> [ExportPreset] {
        project.outputPresets.compactMap(ExportPreset.init(argument:))
    }

    /// The preset the Export sheet starts with: the project's first output, else the shape's.
    public static func primaryPreset(_ project: Project) -> ExportPreset {
        outputPresets(project).first ?? (project.width > project.height ? .youtube1080 : .tiktok)
    }

    /// The preset a loudness measurement uses: the project's first output, else Quick Draft — no platform, so the
    /// target is the project's own (never a guessed platform's).
    public static func measurePreset(_ project: Project) -> ExportPreset { outputPresets(project).first ?? .quickDraft }

    /// What the review measures against: the measuring export and the outputs' platforms.
    public static func targets(_ project: Project) -> ReviewTargets {
        ReviewTargets(
            measureArguments: ["preset": .string(measurePreset(project).argument)], measuresPicture: true,
            platforms: outputPresets(project).compactMap(\.platform))
    }

    /// Issue IDs the picture checks make (`Review+Picture.swift`).
    public static let pictureIssuePrefixes = ["black-", "still-", "jump-", "shot-", "text-contrast"]

    /// Whether the issue comes from the picture checks, so verifying it samples the picture again.
    public static func isPicture(_ id: String) -> Bool { pictureIssuePrefixes.contains(where: id.hasPrefix) }

    /// What verifying a loudness issue says: it is measured only by a normalized export.
    public static func loudnessNote(_ id: String) -> String? {
        id.hasPrefix("loudness") || id.hasPrefix("true-peak") ? "loudness needs a normalized export of this revision" : nil
    }

    /// `review run --from --to`: the frames `[from, to)` whose issues the call lists; nil for the whole edit.
    public static func range(_ arguments: CommandArguments) throws -> Range<Int>? {
        let from = arguments.optionalInt("from"), to = arguments.optionalInt("to")
        guard from != nil || to != nil else { return nil }
        let start = from ?? 0, end = to ?? Int.max
        guard end > start else { throw RPCFailure(-32602, "--to must be after --from") }
        return start..<end
    }

    /// The round `sinceRev` names; nil without `sinceRev`; throws when this session has no review of it.
    public static func previousRound(_ arguments: CommandArguments, rounds: [Round]) throws -> Round? {
        guard let revision = arguments.optionalInt("sinceRev") else { return nil }
        guard let round = rounds.last(where: { $0.revision == revision }) else {
            throw RPCFailure(-32602, "No review of that revision in this session; reviewed: "
                + rounds.map { "\($0.revision)" }.joined(separator: ", "))
        }
        return round
    }

    /// The rounds with `round` as the latest: one per revision (a later review of the same revision replaces it),
    /// the last 20 kept.
    public static func adding(_ round: Round, to rounds: [Round]) -> [Round] {
        var rounds = rounds
        if rounds.last?.revision == round.revision { rounds.removeLast() }
        rounds.append(round)
        return Array(rounds.suffix(20))
    }

    /// The issues `review.run` lists: those in `range`, at least `minSeverity`, without the accepted ones unless
    /// `accepted` is asked for (they are settled, B7); `inRange` is what the summary counts, `hidden` the accepted IDs
    /// left out.
    public static func listed(
        _ all: [ReviewIssue], _ arguments: CommandArguments, range: Range<Int>?
    ) -> (inRange: [ReviewIssue], issues: [ReviewIssue], hidden: [String]) {
        let inRange = range.map { range in all.filter { TimelineReview.issue($0, overlaps: range) } } ?? all
        var issues = inRange
        if let minimum = arguments.optionalString("minSeverity").flatMap(ReviewSeverity.init(rawValue:)) {
            issues = issues.filter { $0.severity <= minimum }
        }
        let hidden = arguments.bool("accepted") ? [] : issues.filter { $0.accepted != nil }.map(\.id)
        return (inRange, issues.filter { !hidden.contains($0.id) }, hidden)
    }

    /// The issue `id` as the last review of an earlier revision saw it, else as the latest review saw it.
    public static func before(_ id: String, rounds: [Round], revision: Int) throws -> (issue: ReviewIssue, revision: Int) {
        guard let round = rounds.last(where: { $0.revision != revision && $0.issues.contains { $0.id == id } })
            ?? rounds.last(where: { $0.issues.contains { $0.id == id } }),
            let issue = round.issues.first(where: { $0.id == id })
        else { throw RPCFailure(-32602, "\(id) is not in a review of this session; run review run first") }
        return (issue, round.revision)
    }

    /// The last review of an earlier revision, else the latest.
    public static func earlier(_ rounds: [Round], revision: Int) -> Round? {
        rounds.last { $0.revision != revision } ?? rounds.last
    }

    /// The IDs `review.verify` checks: `all` (the errors and warnings of the earlier review) or a comma list.
    public static func verifyIDs(_ list: String, earlier: Round?) -> [String] {
        list == "all"
            ? (earlier?.issues ?? []).filter { $0.severity != .info }.map(\.id)
            : list.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// The frames verifying `issues` measures: their span with a second's margin, within the edit.
    public static func verifyRange(_ issues: [ReviewIssue], project: Project) -> Range<Int>? {
        guard let first = issues.map(\.frame).min() else { return nil }
        let margin = Int(project.fps.value.rounded())
        let last = issues.map { $0.endFrame ?? $0.frame + 1 }.max() ?? first + 1
        let lower = max(0, first - margin), upper = min(project.duration, last + margin)
        return lower < upper ? lower..<upper : lower..<lower
    }

    /// `review.verify ID`: the issue before and now, with what was measured and the issues near it (the still window
    /// is added by the document).
    public static func verifyResult(
        _ id: String, before: (issue: ReviewIssue, revision: Int), now: [ReviewIssue], range: Range<Int>, revision: Int
    ) -> [String: JSONValue] {
        let after = now.first { $0.id == id }
        let picture = isPicture(id)
        return [
            "id": .string(id), "status": .string(after == nil ? "fixed" : "persisting"),
            "before": before.issue.json, "beforeRev": .integer(before.revision), "after": after?.json ?? .null,
            "rev": .integer(revision),
            "measured": .string(loudnessNote(id)
                ?? (picture ? "picture re-sampled over frames \(range.lowerBound)–\(range.upperBound)" : "review re-run")),
            "nearby": .array(now.filter { $0.id != id && range.contains($0.frame) }.map(\.json)),
        ]
    }

    /// A row of `review.verify all`: fixed, or persisting with the issue now (the window is added by the document).
    public static func verifyRow(_ id: String, beforeRevision: Int, after: ReviewIssue?) -> [String: JSONValue] {
        var row: [String: JSONValue] = [
            "id": .string(id), "beforeRev": .integer(beforeRevision), "status": .string(after == nil ? "fixed" : "persisting"),
        ]
        if let after { row["after"] = after.json }
        if let note = loudnessNote(id) { row["measured"] = .string(note) }
        return row
    }

    /// `review.verify all`: the counts, the rows and the errors and warnings the earlier review did not have.
    public static func verifySummary(_ rows: [[String: JSONValue]], now: [ReviewIssue], earlier: Round?, revision: Int) -> JSONValue {
        let persisting = rows.filter { $0["status"] == .string("persisting") }.count
        return .object([
            "rev": .integer(revision), "fixed": .integer(rows.count - persisting), "persisting": .integer(persisting),
            "issues": .array(rows.map(JSONValue.object)),
            "new": .array(now.filter { issue in
                issue.severity != .info && !(earlier?.issues ?? []).contains { $0.id == issue.id }
            }.map(\.json)),
        ])
    }

    /// `review.accept`: the project's `review` with the issue accepted for `reason` (or, with `remove`, reopened),
    /// recorded with the revision, the author and the issue's severity when it is in the current review (#507-31).
    public static func accepting(
        _ arguments: CommandArguments, project: Project, author: Author, severity: ReviewSeverity?
    ) throws -> (patch: JSONValue, accepted: [String: JSONValue], label: String) {
        let id = try arguments.string("id")
        var review = project["review"]?.object ?? [:]
        var accepted = review["accepted"]?.object ?? [:]
        let remove = arguments.bool("remove")
        if remove {
            guard accepted.removeValue(forKey: id) != nil else { throw RPCFailure(-32602, "\(id) is not accepted") }
        } else {
            guard let reason = arguments.optionalString("reason") else { throw RPCFailure(-32602, "Give the reason") }
            var record: [String: JSONValue] = [
                "reason": .string(reason), "rev": .integer(project.revision), "author": .string(author.rawValue),
            ]
            if let severity { record["severity"] = .string(severity.rawValue) }
            accepted[id] = .object(record)
        }
        review["accepted"] = accepted.isEmpty ? nil : .object(accepted)
        return (review.isEmpty ? .null : .object(review), accepted, remove ? "Reopen review issue" : "Accept review issue")
    }

    /// The fix commands the Review panel applies itself (an edit or an export); other fixes go to the agent.
    public static let appliedFixCommands: Set = ["timeline.apply", "timeline.close-gap", "export.start", "review.measure", "project.format"]

    /// Whether the Review panel can apply `fix` itself.
    public static func canApply(_ fix: ReviewFix) -> Bool { appliedFixCommands.contains(fix.command ?? "") }

    /// Plugin and provider IDs whose review checks the project turns off (`review.disabledChecks`).
    public static func disabledChecks(_ project: Project) -> Set<String> {
        Set(project["review"]?.object["disabledChecks"]?.array.compactMap(\.string) ?? [])
    }

    /// The text whose contrast the measure samples: every title, and at most eight captions spread over the edit
    /// (they share one look); 48 at most.
    public static func contrastRows(_ layout: JSONValue) -> [JSONValue] {
        guard case .array(let rows)? = layout.object["items"] else { return [] }
        let captions = rows.filter { $0.object["trackRole"]?.string == TrackRole.captions }
        let step = max(1, captions.count / 8)
        let picked = rows.filter { $0.object["trackRole"]?.string != TrackRole.captions }
            + captions.enumerated().filter { $0.offset % step == 0 }.prefix(8).map(\.element)
        return Array(picked.prefix(48))
    }

    /// The measured contrast rows by item ID.
    public static func contrasts(_ rows: [JSONValue]) -> [String: ReviewPicture.TextContrast] {
        var result: [String: ReviewPicture.TextContrast] = [:]
        for row in rows {
            guard let id = row.object["id"]?.string, let contrast = row.object["contrast"]?.object,
                let ratio = contrast["ratio"]?.double, let frame = contrast["frame"]?.int
            else { continue }
            result[id] = ReviewPicture.TextContrast(ratio: ratio, frame: frame)
        }
        return result
    }

    /// `review.sync --events`: the events to time (cuts by default) and whether impacts are asked for.
    public static func syncEvents(_ list: String?) throws -> (kinds: Set<ReviewSync.Event>, impacts: Bool) {
        guard let list else { return ([.cuts], false) }
        let names = list.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        let kinds = try Set(names.filter { $0 != "impacts" }.map { name in
            guard let event = ReviewSync.Event(rawValue: name) else {
                throw RPCFailure(-32602, "Unknown event \(name): use cuts, text, sfx, captions or impacts")
            }
            return event
        })
        return (kinds, names.contains("impacts"))
    }

    /// The platform data's version and origin.
    static var platformData: JSONValue {
        .object(["version": .string(PlatformData.current.version), "origin": .string(PlatformData.current.origin)])
    }

    /// `platforms.get` without an id: every platform with the project's overrides, which are outputs, the layout
    /// platform and each output's loudness target.
    public static func platformsJSON(_ project: Project, facts: Bool) -> JSONValue {
        let profile = ReviewProfile(project)
        let presets = outputPresets(project)
        let outputs = Set(presets.compactMap(\.platform?.id))
        return .object([
            "platforms": .array(OutputPlatform.all.map { platform in
                var row = profile.applying(to: platform).json.object
                row["output"] = .bool(outputs.contains(platform.id))
                row["overridden"] = .bool(profile.applying(to: platform) != platform)
                if facts { row["facts"] = .object(platform.facts.mapValues(\.json)) }
                return .object(row)
            }),
            "data": platformData,
            "layout": targets(project).layoutPlatform(for: project)?.json ?? .null,
            "targets": .object(Dictionary(uniqueKeysWithValues: presets.map { preset in
                let target = project.loudnessTarget(preset: preset.argument, platform: preset.platform)
                return (preset.argument, JSONValue.object([
                    "integratedLUFS": .number(target.lufs), "truePeakDbTP": .number(target.truePeak),
                ]))
            })),
        ])
    }

    /// `platforms.get --id`: one platform with the project's overrides and its facts.
    public static func platformJSON(_ id: String, project: Project) throws -> JSONValue {
        guard let platform = OutputPlatform.named(id) else {
            throw RPCFailure(
                -32602,
                "Unknown platform \(id); use " + OutputPlatform.all.map(\.id).joined(separator: ", ")
                    + " or an export preset made for one (youtube-1080, youtube-4k)")
        }
        let applied = ReviewProfile(project).applying(to: platform)
        var row = applied.json.object
        row["facts"] = .object(platform.facts.mapValues(\.json))
        row["overridden"] = .bool(applied != platform)
        row["data"] = platformData
        return .object(row)
    }

    /// The project's tolerances for `review.compare` (`review.compare`).
    public static func compareTolerances(_ project: Project) -> [String: Double] {
        (project["review"]?.object["compare"]?.object ?? [:]).compactMapValues(\.double)
    }
}
