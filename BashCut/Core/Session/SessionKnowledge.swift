import BashCutAgent
import BashCutAutomation
import BashCutEditor
import BashCutProject
import Foundation

/// Agent knowledge reads both hosts run (spec 15 §7.1 step 6b): memos, lessons, preferences, facts, claims, proposals,
/// history and verdicts, read from the project's and the user's knowledge folders. Writes stay in the app, which asks
/// the user to approve changes every project reads.
public extension ProjectSession {
    /// The open project's knowledge, every project's (the user library's) and the legacy memos agents wrote before.
    var knowledgeStore: AgentKnowledgeStore {
        AgentKnowledgeStore(
            project: fileURL?.deletingLastPathComponent(),
            user: AgentKnowledgeStore.userFolder(applicationSupport: Self.libraryApplicationSupport),
            legacyFolders: [host?.sessionSettings.workspace, FileManager.default.homeDirectoryForCurrentUser]
                .compactMap { $0 })
    }

    /// `knowledge get`: both memos, the project's skills with their text, how far each memo is split, the legacy memo.
    func knowledgeJSON() -> JSONValue {
        let store = knowledgeStore
        var result: [String: JSONValue] = [
            "memo": .string(store.memo(.project)),
            "userMemo": .string(store.memo(.user)),
            "project": store.project.map { .string($0.path) } ?? .null,
            "skills": .array(store.skills().map { skill in
                let file = skill.url.appendingPathComponent("SKILL.md")
                return .object([
                    "name": .string(skill.name), "claude": .bool(skill.claude), "codex": .bool(skill.codex),
                    "path": .string(file.path), "text": .string(Self.skillFileText(file)),
                ])
            }),
            "memoSplit": .object(Dictionary(uniqueKeysWithValues: KnowledgeScope.allCases.map { scope in
                (scope.rawValue, JSONValue.string(store.memoSplitState(scope)))
            })),
        ]
        if let legacy = store.legacyMemo() {
            result["legacy"] = .object(["path": .string(legacy.url.path), "text": .string(legacy.text)])
        }
        return .object(result)
    }

    /// A skill's text, or empty when it cannot be read (it was removed while listed).
    private static func skillFileText(_ file: URL) -> String {
        do { return try String(contentsOf: file, encoding: .utf8) } catch {
            DebugLog.error(.automation, "skill not read", error: error)
            return ""
        }
    }
}

extension ProjectSession {
    func registerKnowledgeCommands(_ commands: inout SessionCommands) {
        commands.handle("knowledge.get") { session, _, _ in session.knowledgeJSON() }
        commands.handle("knowledge.lessons") { session, arguments, _ in
            let filter = KnowledgeFilter(
                query: arguments.optionalString("query") ?? "",
                scope: try KnowledgeJSON.scope(arguments.optionalString("scope")),
                status: try KnowledgeJSON.lessonStatus(arguments.optionalString("status")),
                tag: arguments.optionalString("tag"),
                sort: arguments.optionalString("sort").flatMap(KnowledgeFilter.Sort.init(rawValue:)) ?? .newest)
            return try .array(filter.apply(session.knowledgeStore.lessons(filter.scope)).map(KnowledgeJSON.json))
        }
        for kind in KnowledgeValueKind.allCases {
            commands.handle("knowledge.\(kind.rawValue)") { session, arguments, _ in
                let scope = kind == .facts ? .project : try KnowledgeJSON.scope(arguments.optionalString("scope"))
                let key = arguments.optionalString("key")
                return try .array(session.knowledgeStore.values(kind, scope: scope)
                    .filter { key == nil || $0.key == key }.map(KnowledgeJSON.json))
            }
        }
        commands.handle("knowledge.claims") { session, _, _ in
            try .array(session.knowledgeStore.claims().map { try KnowledgeJSON.json($0, scope: .project) })
        }
        commands.handle("knowledge.proposals") { session, arguments, _ in
            let store = session.knowledgeStore
            let scope = try KnowledgeJSON.scope(arguments.optionalString("scope"))
            return try .array(store.proposals(scope).map { try KnowledgeJSON.json($0, type: "lesson") }
                + store.valueProposals(scope).map(KnowledgeJSON.json))
        }
        commands.handle("knowledge.history") { session, arguments, _ in
            let kind = try arguments.optionalString("kind").map { name in
                guard let kind = KnowledgeChange.Kind(rawValue: name) else {
                    throw RPCFailure(-32602, "kind must be lesson, prefs, facts, memo or skill")
                }
                return kind
            }
            return try .array(session.knowledgeStore.history(
                KnowledgeJSON.scope(arguments.optionalString("scope")), kind: kind,
                target: arguments.optionalString("target"), limit: arguments.optionalInt("limit") ?? 50)
                .map(KnowledgeJSON.json))
        }
        commands.handle("knowledge.verdicts") { session, arguments, _ in
            guard session.fileURL != nil else { throw RPCFailure(-32602, "Save the project first") }
            let verdict = try arguments.optionalString("verdict").map { name in
                guard let kind = KnowledgeVerdict.Kind(rawValue: name) else {
                    throw RPCFailure(-32602, "verdict must be keep, undo, reject or edit")
                }
                return kind
            }
            return session.knowledgeStore.verdictsJSON(
                verdict: verdict, subject: arguments.optionalString("subject"), limit: arguments.optionalInt("limit") ?? 20)
        }
    }

    func registerLibraryReadCommands(_ commands: inout SessionCommands) {
        commands.handle("library.list") { session, arguments, _ in
            let catalog = session.libraryCatalog
            let usage = try catalog.usage()
            return LibraryEdit.list(
                try catalog.items(matching: LibraryEdit.filter(arguments)), arguments: arguments, usage: usage,
                favorites: Set(try catalog.favorites()), recent: arguments.bool("recent") ? try catalog.recent() : [])
        }
        commands.handle("library.get") { session, arguments, _ in
            let catalog = session.libraryCatalog
            let item = try catalog.item(try arguments.string("id"), scope: LibraryEdit.scope(arguments))
            guard case .object(var result) = item.json(usage: try catalog.usage()[item.reference], includeHistory: true)
            else { return .null }
            result["favorite"] = .bool(try catalog.favorites().contains(item.reference))
            result["fileURL"] = catalog.fileURL(of: item).map { .string($0.path) } ?? .null
            return .object(result)
        }
        commands.handle("library.stats") { session, arguments, _ in
            let catalog = session.libraryCatalog
            let kinds = LibraryEdit.filter(arguments).kinds
            return try await LibraryWorker.shared.run { try catalog.stats(kinds: kinds) }
        }
    }
}

/// Knowledge entries as command results, and the arguments that pick them.
public enum KnowledgeJSON {
    public static func scope(_ value: String?) throws -> KnowledgeScope? {
        guard let value else { return nil }
        guard let scope = KnowledgeScope(rawValue: value) else {
            throw RPCFailure(-32602, "scope must be project or user")
        }
        return scope
    }

    public static func lessonStatus(_ value: String?) throws -> LessonStatus? {
        guard let value else { return nil }
        guard let status = LessonStatus(rawValue: value) else {
            throw RPCFailure(-32602, "status must be proposed, active or disabled")
        }
        return status
    }

    private static let entryEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    /// An entry's stored fields plus the scope it was read from.
    public static func json<Entry: Encodable>(_ entry: Entry, scope: KnowledgeScope) throws -> JSONValue {
        guard case .object(var fields) = try JSONDecoder().decode(JSONValue.self, from: entryEncoder.encode(entry)) else {
            return .null
        }
        fields["scope"] = .string(scope.rawValue)
        return .object(fields)
    }

    public static func json(_ lesson: KnowledgeLesson) throws -> JSONValue { try json(lesson, scope: lesson.scope) }
    public static func json(_ proposal: KnowledgeValueProposal) throws -> JSONValue {
        try json(proposal, type: "value", scope: proposal.scope)
    }

    /// A proposal in `knowledge proposals`: the entry plus `type` (`lesson` or `value`).
    public static func json(_ lesson: KnowledgeLesson, type: String) throws -> JSONValue {
        try json(lesson, type: type, scope: lesson.scope)
    }

    public static func json<Entry: Encodable>(_ entry: Entry, type: String, scope: KnowledgeScope) throws -> JSONValue {
        guard case .object(var fields) = try json(entry, scope: scope) else { return .null }
        fields["type"] = .string(type)
        return .object(fields)
    }

    public static func json(_ value: KnowledgeValue) throws -> JSONValue { try json(value, scope: value.scope) }

    /// A history change: its stored fields, its scope, and `diff` (a unified line diff of before and after).
    public static func json(_ change: KnowledgeChange) throws -> JSONValue {
        guard case .object(var fields) = try json(change, scope: change.scope) else { return .null }
        fields["diff"] = .string(change.diff)
        fields["revertible"] = .bool(change.isRevertible)
        return .object(fields)
    }
}
