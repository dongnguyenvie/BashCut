import BashCutProject
import Foundation

/// `review.packet` (P1-E4, spec 13 §6.2): what goes in a critic's folder. The document gathers the measurements, the
/// sheets and the run log; the files' contents, what is missing and the README come from here.
public extension ReviewEdit {
    /// The checks a critic judges: the kit's generic ones, then the plan's (a recipe's), with the plan's promise.
    static func packetChecks(_ project: Project) -> JSONValue {
        let plan = project["plan"]?.object ?? [:]
        return .object([
            "generic": .array(WorkflowChecklist.genericChecks), "plan": plan["checks"] ?? .array([]),
            "promise": plan["promise"] ?? .null,
        ])
    }

    /// The draft packet's `plan.json`: the brief, the plan, the review profile, the outputs and the length.
    static func packetPlan(_ project: Project) -> JSONValue {
        .object([
            "brief": project["brief"] ?? .null, "plan": project["plan"] ?? .null, "review": project["review"] ?? .null,
            "outputs": .array(project.outputPresets.map(JSONValue.string)),
            "durationSeconds": .number(Double(project.duration) / project.fps.value),
        ])
    }

    /// The draft packet's `digest.json`: what changed since `previous`, the last review round of an earlier revision.
    static func packetDigest(_ project: Project, since previous: Round?) -> JSONValue {
        guard let previous else {
            return .object(["sinceRev": .null, "note": .string("No earlier review round in this session")])
        }
        var diff = ProjectDerivation.diff(previous.project, project).object
        diff["sinceRev"] = .integer(previous.revision)
        return .object(diff)
    }

    /// What the draft packet lacks a measurement of for this revision.
    static func notMeasured(
        _ project: Project, picture: ReviewPicture?, loudness: ReviewLoudness?, wordSource: String
    ) -> [String] {
        var missing: [String] = []
        if picture?.revision != project.revision { missing.append("picture (review measure)") }
        if loudness?.revision != project.revision { missing.append("loudness (normalized export)") }
        if wordSource == "none" { missing.append("words (media transcribe or captions)") }
        return missing
    }

    /// The draft packet's `measured.json`.
    static func packetMeasured(
        _ project: Project, picture: ReviewPicture?, loudness: ReviewLoudness?, notMeasured: [String]
    ) -> JSONValue {
        .object([
            "picture": picture.map { $0.revision == project.revision ? .bool(true) : .string("stale") } ?? .bool(false),
            "loudness": loudness.map { loudness in
                .object([
                    "integratedLUFS": .number(loudness.integratedLUFS), "truePeakDbTP": .number(loudness.truePeakDbTP),
                    "revision": .integer(loudness.revision),
                ])
            } ?? .null,
            "notMeasured": .array(notMeasured.map(JSONValue.string)),
        ])
    }

    /// The brief fields guessed rather than stated (`status: inferred`).
    static func inferredBrief(_ project: Project) -> [String] {
        (project["brief"]?.object ?? [:]).filter { $0.value.object["status"] == .string("inferred") }.keys.sorted()
    }

    /// What the strategy critic would need but the project lacks (the story sheet is checked by the document).
    static func strategyMissing(_ project: Project) -> [String] {
        let brief = project["brief"]?.object ?? [:]
        let plan = project["plan"]?.object ?? [:]
        var missing: [String] = []
        if brief.isEmpty { missing.append("brief (project set-data brief)") }
        if plan.isEmpty { missing.append("plan (project set-data plan)") }
        if plan["promise"] == nil { missing.append("plan.promise {hook, payoff}") }
        if (plan["sections"]?.array ?? []).isEmpty { missing.append("plan.sections") }
        if plan["mode"] == .string("create"), (plan["options"]?.array ?? []).isEmpty {
            missing.append("plan.options (2–3 story options in create mode)")
        }
        return missing
    }

    /// The strategy packet's JSON files.
    static func strategyFiles(_ project: Project) -> [(String, JSONValue)] {
        [
            ("brief.json", .object([
                "brief": project["brief"] ?? .null, "inferred": .array(inferredBrief(project).map(JSONValue.string)),
                "outputs": .array(project.outputPresets.map(JSONValue.string)),
                "contentLanguage": project["contentLanguage"] ?? .null,
            ])),
            ("plan.json", project["plan"] ?? .null),
            ("checks.json", packetChecks(project)),
        ]
    }

    /// Writes each `(name, value)` as sorted, pretty JSON into `folder`; returns the names.
    static func writePacketFiles(_ files: [(String, JSONValue)], to folder: URL) throws -> [String] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        for (name, value) in files { try encoder.encode(value).write(to: folder.appendingPathComponent(name), options: .atomic) }
        return files.map(\.0)
    }

    /// The draft packet's README.
    static func draftReadme(revision: Int) -> String {
        """
        # Review packet, revision \(revision)

        - plan.json: the brief, the plan, the review profile and the outputs
        - checks.json: the checks to judge as a viewer — the kit's generic ones, the plan's, and the promise
        - digest.json: what changed since the last review round
        - issues.json: measured issues, counts and the round diff
        - shots.json, word-landing.json: shots and cuts on Main, words against cuts and titles
        - coverage.json: the described shot each clip plays, and the plan's script beats against the words heard
        - measured.json: what was measured and what was not
        - sheet-*.png: a contact sheet at every cut and title

        """
    }

    /// The strategy packet's README, listing what is missing.
    static func strategyReadme(revision: Int, missing: [String]) -> String {
        """
        # Strategy packet, revision \(revision)

        Judge the plan before the rough cut: one message; promise.payoff answers promise.hook; it fits the brief;
        the plan's checks that apply to a plan. Fields in brief.json › inferred were guessed: check each guess.

        - brief.json: the brief, the fields inferred rather than stated, the outputs and the language
        - plan.json: the plan (mode, options, promise, sections, shots, checks)
        - checks.json: the kit's generic checks, the plan's, and the promise
        - sheet-*.png: the timeline so far, when there is one

        Missing: \(missing.isEmpty ? "nothing" : missing.joined(separator: "; "))

        """
    }

    /// The process packet's README.
    static func processReadme(revision: Int) -> String {
        """
        # Process packet, revision \(revision)

        Judge how the edit was made: required stages skipped, stages done without evidence, skills not read,
        audits missing or self-run, and claims in the hand-off summary the log does not back. Write the lessons
        for bc:self-learn.

        - checklist.json: run checklist (stages, skills read, status, evidence, audits, open)
        - run-log.json: the current run's log
        - changes.json: timeline changes (label, author, why, evidence)

        """
    }

    /// The result of `review.packet`: the folder, the revision, the point and the files written (README first).
    static func packetResult(
        _ folder: URL, revision: Int, point: String, files: [String], extra: [String: JSONValue] = [:]
    ) -> JSONValue {
        var result: [String: JSONValue] = [
            "path": .string(folder.path), "revision": .integer(revision), "point": .string(point),
            "files": .array((["README.md"] + files).map(JSONValue.string)),
        ]
        result.merge(extra) { $1 }
        return .object(result)
    }
}
