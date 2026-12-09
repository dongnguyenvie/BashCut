import BashCutAgent
import BashCutAutomation
import BashCutEngine
import BashCutProject
import BashCutStorage
import Foundation
import Testing

@testable import BashCutSession

/// Knowledge and library reads in a headless session (spec 15 §7.1 step 6b). The project lives in a temporary folder
/// and the checks read only its project-scoped entries; nothing is written outside it.
@MainActor struct HeadlessKnowledgeTests {
    @Test("knowledge and library reads answer from the project's folders without the app")
    func reads() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bashcut-knowledge-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent(ProjectStorage.projectFileName)
        try Project(name: "Knowledge").data().write(to: file)

        let host = HeadlessSessionHost(settings: SessionSettings(agentsCanEdit: false, agentActionsAutoApproved: false))
        let registry = CommandRegistry(host: .headless)
        let session = try await ProjectSession.open(
            file, host: host, engine: AVFoundationRenderEngine(), registry: registry)
        defer { session.releaseLock(); withExtendedLifetime(host) {} }
        session.registerCommands(on: registry)
        let token = registry.issueToken(author: .claude)
        func call(_ method: String, _ params: [String: JSONValue] = [:]) async -> RPCResponse {
            await session.registry.handle(RPCRequest(method: method, params: params, token: token))
        }

        let store = session.knowledgeStore
        #expect(store.project?.standardizedFileURL == root.standardizedFileURL)
        let source = KnowledgeSource(agent: "user")
        try store.writeMemo("Cut on the beat.", scope: .project, source: source)
        let lesson = try store.addLesson(title: "Trim long pauses", scope: .project, source: source)
        _ = try store.setValue(.facts, key: "audience", value: "cooks", scope: .project, source: source)
        _ = try LibraryStore.project(root: root)
            .add(LibraryItem(id: "warm", kind: .look, name: "Warm",
                             params: ["color": .object(["exposure": .number(0.5)])], scope: .project))

        let knowledge = await call("knowledge.get")
        #expect(knowledge.result?.object["memo"]?.string?.contains("Cut on the beat.") == true,
                "\(String(describing: knowledge.error))")
        let lessons = await call("knowledge.lessons", ["scope": .string("project")])
        #expect(lessons.result?.array.compactMap { $0.object["id"]?.string } == [lesson.id],
                "\(String(describing: lessons.error))")
        let facts = await call("knowledge.facts", ["key": .string("audience")])
        #expect(facts.result?.array.first?.object["value"] == .string("cooks"), "\(String(describing: facts.error))")
        let history = await call("knowledge.history", ["scope": .string("project")])
        #expect(history.result?.array.isEmpty == false, "\(String(describing: history.error))")
        let wrong = await call("knowledge.lessons", ["scope": .string("team")])
        #expect(wrong.error?.code == -32602)

        let library = await call("library.list", ["scope": .string("project")])
        #expect(library.result?.array.compactMap { $0.object["id"]?.string } == ["warm"],
                "\(String(describing: library.error))")
        let item = await call("library.get", ["id": .string("warm"), "scope": .string("project")])
        #expect(item.result?.object["name"] == .string("Warm"), "\(String(describing: item.error))")

        // Writes stay in the app.
        let write = await call("knowledge.memo", ["text": .string("x")])
        #expect(write.error?.category == .hostUnsupported, "\(String(describing: write.error))")
    }
}
