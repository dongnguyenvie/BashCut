import BashCutEngine
import BashCutProject
import Foundation

/// The checks plan check runs on the scratch build: fonts, style units, review limits, title sizes and the
/// voiceover lines' and graphics' rows.
extension PlanEdit {
    /// Plate padding or radius above this many font sizes reads as pixels: no designed plate reaches it.
    public static let plateUnitsLimit = 2.0

    /// Titles whose font lacks letters of the project's content language, or is not on this Mac.
    public static func fontProblems(_ after: Project, contentLanguage: String) -> [PlanCut.Problem] {
        after.tracks.flatMap(\.items).compactMap { item -> PlanCut.Problem? in
            guard let entry = item.fields[PlanCut.tag]?.string, item["text"] != nil else { return nil }
            let font = item["textStyle"]?.object["font"]?.string ?? TextPresetStyle.font(item.textPreset)
            if !ProjectFonts.isAvailable(font) {
                return PlanCut.Problem(
                    id: "font-missing", severity: "error", entry: entry,
                    detail: "Font \(font) is not on this Mac (it would draw as Helvetica): pick one from fonts list")
            }
            guard !contentLanguage.isEmpty, ProjectFonts.covers(font, language: contentLanguage) == false else { return nil }
            return PlanCut.Problem(
                id: "font-language", severity: "error", entry: entry,
                detail: "Font \(font) lacks letters of \(contentLanguage): pick one from fonts list --covers, such as "
                    + "System-CondensedBlack or Arial-BoldMT", facts: ["font": .string(font)])
        }
    }

    /// Style values that cannot be meant: an outline under 1 pt (`strokeWidth` is in points, unlike `size`); a
    /// plate padding or radius given in pixels (they are × font size, so 20 draws a plate 20 font sizes round: an
    /// ellipse or a pill); one problem per entry and kind (captions share one).
    public static func styleProblems(_ after: Project) -> [PlanCut.Problem] {
        after.tracks.flatMap(\.items).flatMap { item -> [PlanCut.Problem] in
            guard let entry = item.fields[PlanCut.tag]?.string, let style = item["textStyle"]?.object else { return [] }
            var problems: [PlanCut.Problem] = []
            if let width = style["strokeWidth"]?.double, width > 0, width < 1 {
                problems.append(PlanCut.Problem(
                    id: "stroke-units", severity: "warning", entry: entry,
                    detail: "strokeWidth is in points (0–50), not a share like size: \(width) draws no visible outline; "
                        + "give it in points as the inspector's Outline (0–12 pt), or use a background",
                    facts: ["strokeWidth": .number(width)]))
            }
            let plates: [(String, [String: JSONValue]?)] = [
                ("background", style["background"]?.object), ("emphasis.plate", style["emphasis"]?.object["plate"]?.object)
            ]
            for (name, plate) in plates {
                guard let plate else { continue }
                let large = ["padding", "radius"].compactMap { key -> (String, Double)? in
                    guard let value = plate[key]?.double, value > plateUnitsLimit else { return nil }
                    return ("\(name).\(key)", value)
                }
                guard !large.isEmpty else { continue }
                problems.append(PlanCut.Problem(
                    id: "plate-units", severity: "warning", entry: entry,
                    detail: large.map { "\($0.0) \($0.1)" }.joined(separator: ", ")
                        + " is × font size, not pixels: the plate grows past its text and rounds into an ellipse; "
                        + "give padding about 0.3 and radius about 0.2 (0.5 for a pill)",
                    facts: Dictionary(uniqueKeysWithValues: large.map { ($0.0, JSONValue.number($0.1)) })))
            }
            return problems
        }
        .reduce(into: [PlanCut.Problem]()) { result, problem in
            if !result.contains(where: { $0.entry == problem.entry && $0.id == problem.id }) { result.append(problem) }
        }
    }

    /// Each title's smallest line as a share of the frame's short side (`textShare`), the measure review.minTextSize
    /// uses, so a template that shrinks a line shows before the build.
    public static func titleSizes(_ titles: [JSONValue], on after: Project, context: ReviewContext) -> [JSONValue] {
        let items = after.tracks.flatMap(\.items)
        return titles.map { title in
            var fields = title.object
            guard let id = fields["id"]?.string,
                let item = items.first(where: { $0.fields[PlanCut.tag] == .string(id) && $0["text"] != nil }),
                let share = TimelineReview.smallestTextShare(item, in: after, context: context)
            else { return title }
            fields["textShare"] = .number((share * 1_000).rounded() / 1_000)
            return .object(fields)
        }
    }

    /// The limits a review of the built edit reads and nobody set, listed at once so they are chosen with the plan;
    /// and `plan.cut.review` values out of range.
    public static func reviewProblems(_ review: [String: JSONValue]?, built: Project?, project: Project) -> [PlanCut.Problem] {
        var problems: [PlanCut.Problem] = []
        var profiled = built ?? project
        if let review { profiled["review"] = .object(review) }
        let profile = ReviewProfile(profiled)
        let unset = TimelineReview.applicableLimits(profiled).filter { profile[$0] == nil }
        if !unset.isEmpty {
            problems.append(PlanCut.Problem(
                id: "review-profile-unset", severity: "warning", entry: nil,
                detail: "Review limits this edit needs are unset, so review run stays incomplete: "
                    + unset.joined(separator: ", ") + ". Choose each from the recipe's ranges in plan.cut.review "
                    + "(written on plan apply) or project set-data review",
                facts: [
                    "unsetLimits": .array(unset.map(JSONValue.string)),
                    // What each limit can hold (seconds, a share 0–1, characters, a contrast ratio), not a choice.
                    "accepts": .object(Dictionary(uniqueKeysWithValues: unset.compactMap { key in
                        ReviewProfile.numberKeys[key].map { (key, JSONValue.string("\($0.lowerBound)…\($0.upperBound)")) }
                    })),
                ]))
        }
        guard let review else { return problems }
        var copy = project
        copy["review"] = .object(review)
        do { try copy.validateReviewSettings() } catch {
            problems.append(PlanCut.Problem(
                id: "review-invalid", severity: "error", entry: nil, detail: "plan.cut." + error.localizedDescription))
        }
        return problems
    }

    /// Speech clips timed by seconds (no quote or words) whose media has no stored transcript, so they get no
    /// captions; clips picked by quote or words already report a missing transcript.
    public static func untranscribedProblems(_ spec: PlanCut.Spec, transcripts: [String: SourceTranscript]) -> [PlanCut.Problem] {
        let timed = spec.clips.filter { $0.role == "speech" && $0.quote == nil && $0.words == nil }
        return Set(timed.map(\.media)).sorted().filter { transcripts[$0] == nil }.map { media in
            PlanCut.Problem(
                id: "no-transcript", severity: "warning", entry: nil,
                detail: "Media \(media) has no stored transcript, so its speech gets no captions: media "
                    + "transcribe --media \(media) first", facts: ["media": .string(media)])
        }
    }

    /// The voiceover lines' and graphics' rows of plan check (with `words`, the words heard during each graphic),
    /// and their problems.
    public static func lineFacts(
        _ spec: PlanCut.Spec, takes: [String: PlanCut.LineTake], placements: [PlanCut.Placement], on after: Project,
        words: Bool
    ) -> (problems: [PlanCut.Problem], fields: [String: JSONValue]) {
        var result: [String: JSONValue] = [:]
        guard !spec.voiceover.isEmpty || !spec.graphics.isEmpty else { return ([], result) }
        let more = PlanCut.lineAndGraphicFacts(spec, takes: takes, placements: placements, on: after)
        var problems = more.problems
        if !more.lines.isEmpty { result["lines"] = .array(more.lines) }
        var graphics = more.graphics
        if words {
            let heard = graphicWords(spec, takes: takes, placements: placements, fps: after.fps.value)
            graphics = graphics.map { row in
                guard case .object(var fields) = row, let id = fields["id"]?.string, let list = heard[id] else { return row }
                fields["words"] = list
                return .object(fields)
            }
        }
        if !graphics.isEmpty { result["graphics"] = .array(graphics) }
        guard spec.captions != nil else { return (problems, result) }
        for line in spec.voiceover where takes[line.id]?.words.isEmpty == true {
            problems.append(PlanCut.Problem(
                id: "no-transcript", severity: "warning", entry: line.id,
                detail: "The line's take has no stored transcript, so it gets no captions: voice lines transcribes the "
                    + "takes it makes (or voice check the take)"))
        }
        return (problems, result)
    }

    /// Per graphic, the voiceover words heard during it, in seconds from its start (`plan check --words`), so a
    /// graphic's motion can land on them.
    public static func graphicWords(
        _ spec: PlanCut.Spec, takes: [String: PlanCut.LineTake], placements: [PlanCut.Placement], fps: Double
    ) -> [String: JSONValue] {
        var timed: [(text: String, at: Double, end: Double)] = []
        for line in spec.voiceover {
            guard let take = takes[line.id], let placed = placements.first(where: { $0.id == line.id }) else { continue }
            let start = Double(placed.at) / fps, end = Double(placed.end) / fps
            let aligned = TextAlignment.cues(script: line.text, heard: take.words).words
            timed += aligned.map { (text: $0.text, at: start + $0.start, end: start + $0.end) }.filter { $0.at < end }
        }
        var rows: [String: JSONValue] = [:]
        for graphic in spec.graphics {
            guard let placed = placements.first(where: { $0.id == graphic.id }) else { continue }
            let start = Double(placed.at) / fps, end = Double(placed.asked.map { placed.at + $0 } ?? placed.end) / fps
            rows[graphic.id] = .array(timed.filter { $0.end > start && $0.at < end }.map {
                .object(["text": .string($0.text), "at": .number(((max(0, $0.at - start)) * 100).rounded() / 100)])
            })
        }
        return rows
    }
}
