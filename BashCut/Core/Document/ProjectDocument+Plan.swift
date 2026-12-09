import BashCutAutomation
import BashCutEditor
import BashCutProject
import Foundation

/// The agent's notes as project data (P1-D1, P1-D2): the brief, the edit plan or any key of its own, read and set as
/// undoable edits; brief and plan are summarised in `context.get` so an agent can resume from them.
extension ProjectDocument {
    func registerPlanCommands() {
        handleAuthored("project.set-data") { document, arguments, author in
            let key = try arguments.string("key")
            return try document.setPlanObject(key, arguments, author: author, label: PlanEdit.dataLabel(key))
        }
    }

    /// Replaces `key` as one undoable edit; null clears it. With merge, objects merge key by key at every depth (null
    /// deletes a key) and arrays or values replace, like `patchItems`.
    func setPlanObject(_ key: String, _ arguments: CommandArguments, author: Author, label: String) throws -> JSONValue {
        let next = try PlanEdit.dataValue(key, arguments, current: project[key])
        do {
            try ProjectPlan.validateNotes(next, key: key)
            let revision = try commit(
                .setProjectProperties(patch: [key: next]), label: label, author: author,
                baseRevision: arguments.int("baseRev"))
            if key == "brief", case .object(let brief) = next, !brief.isEmpty {
                logAutoStage("intake", evidence: ["brief set: " + brief.keys.sorted().joined(separator: ", ")], author: author)
            }
            let stored = project[key] ?? .null
            if arguments.bool("echo") { return .object(["rev": .integer(revision), key: stored]) }
            return ProjectPlan.dataAck(key: key, value: stored, revision: revision)
        } catch let error as ProjectError {
            throw RPCFailure.invalid(error)
        }
    }
}
