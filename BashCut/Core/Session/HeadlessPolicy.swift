import BashCutAutomation
import Foundation

/// What may approve a privileged command headless (spec 15 §5), where no approval sheet can ask: the launch flags
/// (`--allow`, `--allow-overwrite`), the project's `.bashcut/headless-policy.json` and the app's auto-approve
/// setting. All are written by the user; no command writes them. The default is refuse.
public struct HeadlessPolicy: Sendable, Equatable {
    /// The methods a flag or policy file may allow. Approving `batch.run` or `batch.retry` covers the batch's export
    /// steps (#758).
    public static let allowable: Set<String> = ["export.start", "export.otio", "export.fcpxml", "batch.run", "batch.retry"]

    /// `.bashcut/headless-policy.json`: plain JSON the app's Export settings switch writes, or the user by hand.
    public struct File: Codable, Sendable, Equatable {
        public var allow: [String]
        /// Folders, relative to the project folder, outputs may also go to.
        public var outputs: [String]
        public var overwrite: Bool

        public init(allow: [String] = ["export.start"], outputs: [String] = ["render/"], overwrite: Bool = false) {
            self.allow = allow
            self.outputs = outputs
            self.overwrite = overwrite
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            allow = try container.decodeIfPresent([String].self, forKey: .allow) ?? []
            outputs = try container.decodeIfPresent([String].self, forKey: .outputs) ?? []
            overwrite = try container.decodeIfPresent(Bool.self, forKey: .overwrite) ?? false
        }
    }

    public let projectRoot: URL
    /// `--allow METHOD[,…]`.
    public let allowed: Set<String>
    /// `--allow-overwrite`.
    public let allowsOverwrite: Bool

    public init(projectRoot: URL, allowed: Set<String> = [], allowsOverwrite: Bool = false) {
        self.projectRoot = projectRoot
        self.allowed = allowed
        self.allowsOverwrite = allowsOverwrite
    }

    /// The `--allow` list, refusing a method that cannot be allowed headless.
    public static func parseAllow(_ list: String) throws -> Set<String> {
        let methods = Set(list.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
        if let refused = methods.subtracting(allowable).sorted().first {
            throw RPCFailure(-32602, "--allow cannot allow \(refused) headless; use " + allowable.sorted().joined(separator: ", "))
        }
        return methods
    }

    public static func fileURL(projectRoot: URL) -> URL {
        projectRoot.appendingPathComponent(".bashcut/headless-policy.json")
    }

    /// The project's policy file; nil when there is none. A file that is not valid JSON fails, so a typo never
    /// quietly allows or refuses an export.
    public static func read(projectRoot: URL) throws -> File? {
        let url = fileURL(projectRoot: projectRoot)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            return try JSONDecoder().decode(File.self, from: Data(contentsOf: url))
        } catch {
            throw RPCFailure(-32602, "\(url.path) is not a valid headless policy: \(error.localizedDescription)")
        }
    }

    /// Writes or removes the project's policy file (the app's Export settings switch).
    public static func write(_ file: File?, projectRoot: URL) throws {
        let url = fileURL(projectRoot: projectRoot)
        guard let file else {
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            return
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(file).write(to: url, options: .atomic)
    }

    /// Whether the project's policy file allows `export.start` (the Export settings switch); false when it is
    /// missing or unreadable.
    public static func allowsExports(projectRoot: URL) -> Bool {
        do {
            return try read(projectRoot: projectRoot)?.allow.contains("export.start") ?? false
        } catch {
            DebugLog.write(.automation, "headless policy not read: \(error.localizedDescription)")
            return false
        }
    }

    /// Turns headless exports on or off in the project's policy file, keeping what else it holds; the file goes
    /// when nothing is left allowed.
    public static func setAllowsExports(_ allows: Bool, projectRoot: URL) throws {
        var file = try read(projectRoot: projectRoot) ?? File(allow: [])
        file.allow.removeAll { $0 == "export.start" || $0 == "export.otio" || $0 == "export.fcpxml" }
        if allows { file.allow += ["export.start", "export.otio", "export.fcpxml"] }
        if file.outputs.isEmpty { file.outputs = ["render/"] }
        try write(file.allow.isEmpty ? nil : file, projectRoot: projectRoot)
    }

    /// The policy that allows `request` (`flag`, `project` or `app-settings`), or `permission` naming how to allow
    /// it. An allowed request's outputs must stay inside the project folder or the file's `outputs`, and replacing
    /// files needs `overwrite` in the file or `--allow-overwrite`.
    public func decide(_ request: ApprovalRequest, appAutoApproves: Bool) throws -> String {
        let file = try Self.read(projectRoot: projectRoot)
        let policy: String
        if allowed.contains(request.method) {
            policy = "flag"
        } else if let file, file.allow.contains(request.method), Self.allowable.contains(request.method) {
            policy = "project"
        } else if appAutoApproves {
            policy = "app-settings"
        } else {
            throw RPCFailure(
                -32001, "\(request.method) needs approval and no BashCut app is open to ask. Pass --allow \(request.method), "
                    + "turn on Allow headless exports for this project in BashCut Settings › General "
                    + "(\(Self.fileURL(projectRoot: projectRoot).path)), "
                    + "or turn on automatic approval in BashCut Settings › Agents")
        }
        let folders = [projectRoot] + (file?.outputs ?? []).map {
            $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : projectRoot.appendingPathComponent($0).standardizedFileURL
        }
        let roots = folders.map(Self.resolved)
        for output in request.outputs {
            let path = Self.resolved(output).path
            guard roots.contains(where: { path.hasPrefix($0.path.hasSuffix("/") ? $0.path : $0.path + "/") }) else {
                throw RPCFailure(
                    -32001, "\(request.method) headless may write only inside the project folder or the policy's outputs; "
                        + "\(output.path) is outside them")
            }
        }
        if request.overwrites, !allowsOverwrite, file?.overwrite != true {
            throw RPCFailure(
                -32001, "\(request.method) --overwrite needs --allow-overwrite or \"overwrite\": true in "
                    + Self.fileURL(projectRoot: projectRoot).path)
        }
        return policy
    }

    /// `url` with symbolic links resolved in its deepest existing folder (`/var` is `/private/var`), so an output
    /// that does not exist yet compares with the folders it goes into.
    static func resolved(_ url: URL) -> URL {
        var existing = url.standardizedFileURL
        var rest: [String] = []
        while !FileManager.default.fileExists(atPath: existing.path), existing.pathComponents.count > 1 {
            rest.insert(existing.lastPathComponent, at: 0)
            existing.deleteLastPathComponent()
        }
        return rest.reduce(existing.resolvingSymlinksInPath()) { $0.appendingPathComponent($1) }
    }
}
