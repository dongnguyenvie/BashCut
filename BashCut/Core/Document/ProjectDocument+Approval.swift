import AppKit
import BashCutAutomation
import BashCutProject
import Foundation

/// A privileged automation request: shown for approval, or run at once when the user lets agents
/// act without confirmation.
struct PrivilegedRequest {
    let id: UUID
    let autoApproved: Bool

    func json(output: URL) -> JSONValue {
        .object([
            "approval": .string(autoApproved ? "approved" : "pending"), "requestId": .string(id.uuidString),
            "output": .string(output.path),
        ])
    }
}

/// The ID of a job a closure started: a privileged action that ran at once, or a job its `finished` callback needs.
@MainActor
final class StartedJob {
    var id: String?
}

extension ProjectDocument {
    func queuePrivilegedApproval(
        method: String, author: Author, arguments: [String: String],
        action: @escaping @MainActor () throws -> Void
    ) throws -> PrivilegedRequest {
        if settings.agentActionsAutoApproved {
            registry.recordApproval(method: method, author: author, approved: true, automatic: true)
            DebugLog.write(.automation, "auto-approved \(method) from \(author) \(arguments)")
            try action()
            return PrivilegedRequest(id: UUID(), autoApproved: true)
        }
        guard privilegedApproval == nil else {
            throw RPCFailure(-32003, "Another privileged action is awaiting approval", category: .busyApproval)
        }
        let id = UUID()
        privilegedAction = action
        privilegedApproval = PrivilegedApprovalPrompt(
            id: id, method: method, author: author,
            arguments: arguments.sorted { $0.key < $1.key }.map {
                ApprovalArgument(name: $0.key, value: String($0.value.prefix(1_000)))
            })
        NSApp.activate(ignoringOtherApps: true)
        return PrivilegedRequest(id: id, autoApproved: false)
    }

    func resolvePrivilegedApproval(_ approved: Bool) {
        let prompt = privilegedApproval
        let action = privilegedAction
        privilegedApproval = nil
        privilegedAction = nil
        if let prompt {
            registry.recordApproval(method: prompt.method, author: prompt.author, approved: approved)
        }
        guard approved else {
            if let prompt {
                message = String(localized: "Denied \(prompt.method) from \(prompt.author.rawValue.capitalized)")
            }
            return
        }
        do {
            try action?()
        } catch {
            message = error.localizedDescription
        }
    }
}
