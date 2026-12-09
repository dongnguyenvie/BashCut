import BashCutAutomation
import BashCutProject
import BashCutServices
import BashCutStorage
import Foundation

/// Project-data reads both hosts run (spec 15 §7.1 step 2): the agent's notes and credits, the selects store,
/// sibling variants and the export ledger.
extension ProjectSession {
    func registerProjectReads(_ commands: inout SessionCommands) {
        commands.handle("project.data") { session, arguments, _ in session.project[try arguments.string("key")] ?? .null }
        commands.handle("project.credits") { session, _, _ in ProjectCredits.of(session.project).json }
        commands.handle("selects.list") { session, arguments, _ in session.selectsList(status: arguments.optionalString("status")) }
        commands.handle("variants.list") { session, arguments, _ in try session.variantsList(arguments) }
        commands.handle("variants.diff") { session, arguments, _ in try session.variantsDiff(arguments) }
        commands.handle("export.history") { session, arguments, _ in try session.exportHistory(arguments) }
    }

    /// `selects.list`: the selects with `status` (all by default) and the count per status.
    func selectsList(status: String?) -> JSONValue {
        let all = project.selects
        let selects = all.filter { status == nil || $0.status == status }
        return .object([
            "selects": .array(selects.map(\.json)),
            "counts": .object(Dictionary(all.map { ($0.status, JSONValue.integer(1)) }) { old, _ in
                .integer((old.int ?? 0) + 1)
            }),
        ])
    }

    /// `variants.list`: sibling projects that are variants of, or derived from, this one.
    func variantsList(_ arguments: CommandArguments) throws -> JSONValue {
        let (root, _) = try savedProjectRoot()
        let id = project["id"]?.string ?? ""
        let parent = try Self.siblingParent(arguments, root: root)
        let folders: [URL]
        do {
            folders = try FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)
        } catch {
            throw RPCFailure(-32602, "Cannot list \(parent.path): \(error.localizedDescription)")
        }
        let rows: [JSONValue] = folders.sorted { $0.path < $1.path }.compactMap { folder in
            guard let fields = Self.projectFields(folder.appendingPathComponent(ProjectStorage.projectFileName)) else { return nil }
            let variantOf = fields["variant"]?.object["of"]?.object["id"]?.string
            let derivedOf = fields["derivedFrom"]?.object["project"]?.object["id"]?.string
            guard variantOf == id || derivedOf == id else { return nil }
            return .object([
                "path": .string(folder.appendingPathComponent(ProjectStorage.projectFileName).path), "name": fields["name"] ?? .null,
                "kind": .string(variantOf == id ? "variant" : "derived"),
                "changed": fields["variant"]?.object["changed"] ?? .null,
                "select": fields["derivedFrom"]?.object["select"] ?? .null, "rev": fields["rev"] ?? .null,
            ])
        }
        return .object(["variants": .array(rows)])
    }

    /// `variants.diff`: what differs between this project (or `base`) and `other`.
    func variantsDiff(_ arguments: CommandArguments) throws -> JSONValue {
        let read = { (path: String) throws -> (project: Project, root: URL) in
            var url = URL(fileURLWithPath: path)
            if url.pathExtension != "json" { url.appendPathComponent(ProjectStorage.projectFileName) }
            guard let fields = Self.projectFields(url) else { throw RPCFailure(-32602, "Cannot read a project at \(path)") }
            return (Project(fields: fields), url.deletingLastPathComponent())
        }
        let left = try arguments.optionalString("base").map(read)
            ?? (project: project, root: fileURL?.deletingLastPathComponent() ?? URL(fileURLWithPath: "/"))
        let right = try read(try arguments.string("other"))
        return ProjectDerivation.diff(left.project, right.project, leftRoot: left.root, rightRoot: right.root)
    }

    /// A project file's fields, or nil when it is missing or not a JSON object.
    private static func projectFields(_ file: URL) -> [String: JSONValue]? {
        do {
            guard case .object(let fields) = try JSONValue(parsing: Data(contentsOf: file)) else { return nil }
            return fields
        } catch {
            return nil
        }
    }

    /// The saved project's folder and file path.
    public func savedProjectRoot() throws -> (root: URL, path: String) {
        guard let fileURL else { throw RPCFailure(-32602, "Save the project first") }
        return (fileURL.deletingLastPathComponent(), fileURL.path)
    }

    /// Where sibling projects go: `directory`, else the folder that holds this project's folder.
    public static func siblingParent(_ arguments: CommandArguments, root: URL) throws -> URL {
        let parent = arguments.optionalString("directory").map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? root.deletingLastPathComponent()
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: parent.path, isDirectory: &isFolder), isFolder.boolValue else {
            throw RPCFailure(-32602, "\(parent.path) is not a folder")
        }
        return parent
    }
}

/// The export ledger (P3-I2) as both hosts read it.
extension ProjectSession {
    /// `export.history`: the newest `limit` exports of this project.
    func exportHistory(_ arguments: CommandArguments) throws -> JSONValue {
        let root = try ledgerRoot()
        let entries = try exports.ledger.all(projectRoot: root)
        let full = arguments.bool("full")
        let rows = entries.enumerated().reversed().prefix(arguments.optionalInt("limit") ?? 20).map { index, entry in
            Self.ledgerRow(entry, index: index, root: root, full: full)
        }
        return .object(["count": .integer(entries.count), "exports": .array(Array(rows))])
    }

    public func ledgerRoot() throws -> URL {
        guard let root = fileURL?.deletingLastPathComponent() else { throw RPCFailure(-32602, "Save the project first") }
        return root
    }

    public static func ledgerRow(_ entry: StoredExportMetrics, index: Int, root: URL, full: Bool) -> JSONValue {
        var row: [String: JSONValue] = [
            "index": .integer(index), "id": entry.id.map(JSONValue.string) ?? .null,
            "rev": entry.rev.map(JSONValue.integer) ?? .null, "preset": .string(entry.preset), "path": .string(entry.path),
            "seconds": .number(entry.duration),
            "completedAt": .string(ISO8601DateFormatter().string(from: entry.completedAt)),
            "links": .array((entry.links ?? []).map(linkJSON)),
            "outcomes": .bool(entry.id.map { FileManager.default.fileExists(atPath: outcomesURL($0, root: root).path) } ?? false),
        ]
        if let fingerprint = entry.fingerprint?.object {
            row["hook"] = fingerprint["hook"] ?? .null
            row["sections"] = .integer(fingerprint["sections"]?.array.count ?? 0)
            if full { row["fingerprint"] = .object(fingerprint) }
        }
        return .object(row)
    }

    public static func linkJSON(_ link: ExportLink) -> JSONValue {
        .object([
            "url": .string(link.url), "platform": link.platform.map(JSONValue.string) ?? .null,
            "postedAt": link.postedAt.map(JSONValue.string) ?? .null,
        ])
    }

    public static func outcomesURL(_ id: String, root: URL) -> URL {
        root.appendingPathComponent(".bashcut/outcomes/\(id).json")
    }
}
