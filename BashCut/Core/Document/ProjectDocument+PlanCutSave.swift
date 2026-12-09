import BashCutAutomation
import BashCutEditor
import BashCutProject
import Foundation

/// `plan check --save`: the checked list kept as plan.cut without building it (#631).
extension ProjectDocument {
    /// Saves the list `cut` or `patch` gives as plan.cut in one undoable edit when the check's only errors are ones a
    /// later stage resolves (`PlanCut.stagePending`); the result is the check's with `rev` and `saved`.
    func savePlanCut(_ check: PlanCutCheck, _ arguments: CommandArguments, author: Author?) throws -> JSONValue {
        guard let author else { throw RPCFailure(-32001, "A live agent session token is required") }
        let (baseRevision, cut) = try PlanEdit.saveRequest(check, arguments, project: project)
        let label = "Save edit list"
        let result = try commitEdit(
            .setProjectProperties(patch: ["plan": PlanEdit.plan(project, cut: cut)]), label: label, author: author,
            baseRevision: baseRevision)
        var json = check.json.object
        json["rev"] = .integer(result.revision)
        json["saved"] = .bool(true)
        json["changed"] = .bool(result.changed)
        return .object(json)
    }
}
