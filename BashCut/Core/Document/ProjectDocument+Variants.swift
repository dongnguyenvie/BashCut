import BashCutAutomation
import BashCutProject
import BashCutSession
import Foundation

/// Derived projects and variants (P1-D9): sibling project folders written next to this one; nothing in the open
/// project changes, and nothing opens.
extension ProjectDocument {
    func registerVariantCommands() {
        handleAuthored("project.derive") { document, arguments, _ in
            let (root, path) = try document.savedProjectRoot()
            let ids = arguments.optionalString("ids").map { Set($0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }) }
            let selects = document.project.selects.filter { ids?.contains($0.id) ?? ($0.status == "kept") }
            guard !selects.isEmpty else { throw RPCFailure(-32602, "No selects to derive from (mark some kept, or give ids)") }
            let parent = try document.siblingParent(arguments, root: root)
            var created: [JSONValue] = []
            for select in selects {
                let name = "\(document.project.name) – \(select.id)"
                let folder = Self.folder(root.lastPathComponent + "-" + select.id, in: parent)
                let project = try ProjectDerivation.derived(
                    from: document.project, target: .init(root: root, path: path, destination: folder, name: name), select: select)
                let url = try Self.writeSibling(project, to: folder)
                created.append(.object(["select": .string(select.id), "path": .string(url.path)]))
            }
            return .object(["projects": .array(created)])
        }
        handleAuthored("variants.create") { document, arguments, _ in
            let (root, path) = try document.savedProjectRoot()
            let changed = try arguments.string("changed")
            let suffix = try arguments.string("name")
            let folder = Self.folder(root.lastPathComponent + "-" + suffix, in: try document.siblingParent(arguments, root: root))
            let project = ProjectDerivation.variant(
                of: document.project,
                target: .init(root: root, path: path, destination: folder, name: "\(document.project.name) – \(suffix)"),
                changed: changed)
            let url = try Self.writeSibling(project, to: folder)
            return .object(["path": .string(url.path), "changed": .string(changed)])
        }
    }

    func savedProjectRoot() throws -> (root: URL, path: String) { try session.savedProjectRoot() }

    func siblingParent(_ arguments: CommandArguments, root: URL) throws -> URL {
        try ProjectSession.siblingParent(arguments, root: root)
    }

    static func folder(_ name: String, in parent: URL) -> URL {
        parent.appendingPathComponent(
            name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-"), isDirectory: true)
    }

    /// Writes `project` into a new folder; an existing folder is never touched.
    static func writeSibling(_ project: Project, to destination: URL) throws -> URL {
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            throw RPCFailure(-32602, "\(destination.path) already exists; choose another name")
        }
        try project.validate()
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let file = destination.appendingPathComponent("project.bashcut.json")
        try project.data().write(to: file, options: .atomic)
        return file
    }
}
