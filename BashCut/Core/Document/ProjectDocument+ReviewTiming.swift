import BashCutAutomation
import BashCutEditor
import BashCutEngine
import BashCutProject
import Foundation

/// The review commands that stay in the app: `review.compare`, `review.accept` (an edit) and `platforms.get`; the
/// review reads live in the session (`SessionReviewCommands`).
extension ProjectDocument {
    func registerReviewTimingCommands() {
        handle("review.compare") { document, arguments, _ in try document.compareReview(arguments) }
        handleAuthored("review.accept") { document, arguments, author in try document.acceptReviewIssue(arguments, author: author) }
        handle("platforms.get") { document, arguments, _ in
            guard let id = arguments.optionalString("id") else { return document.platformsJSON(facts: arguments.bool("facts")) }
            return try ReviewEdit.platformJSON(id, project: document.project)
        }
    }

    /// Every platform's facts with the project's overrides (`platforms.get` without an id).
    func platformsJSON(facts: Bool) -> JSONValue { ReviewEdit.platformsJSON(project, facts: facts) }

    func syncWords() async -> (words: [ReviewSync.WordSpan], source: String) { await session.syncWords() }

    /// `review.compare` (P1-E8): two measured media, the project's tolerances.
    func compareReview(_ arguments: CommandArguments) throws -> JSONValue {
        let load = { (id: String) throws -> MediaAnalysis in
            guard let record = try self.storedAnalysis(id).record else {
                throw RPCFailure(-32602, "\(id) is not measured yet: media analyze --media \(id)")
            }
            return record
        }
        let reference = try arguments.string("reference"), ours = try arguments.string("ours")
        let tolerances = ReviewEdit.compareTolerances(project)
        var result = ReviewCompare.json(reference: try load(reference), ours: try load(ours), tolerances: tolerances).object
        result["reference"] = .string(reference)
        result["ours"] = .string(ours)
        return .object(result)
    }
}
