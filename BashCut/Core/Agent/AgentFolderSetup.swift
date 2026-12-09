import Foundation

/// Sets one folder up for agents without the app or its socket (`bashcut agent init`): Claude Code reads the kit's
/// plugin from the folder's `.claude/settings.json`, Codex reads `AGENTS.md`, `.agents/skills` and `.codex/config.toml`.
/// Every write is idempotent and leaves content the user wrote alone: JSON files are merged, text files get one block
/// between markers that a re-run replaces, links and copies are only replaced when the kit made them.
public enum AgentFolderSetup {
    public enum Mode: String, Sendable { case reference, copy }

    public struct Request: Sendable, Equatable {
        public var claude = true
        public var codex = true
        public var copy = false
        public var check = false
        public var kit: URL?
        public var directory: URL

        public init(directory: URL) { self.directory = directory }

        public static let usage = "bashcut agent init [--claude] [--codex] [--copy] [--check] [--kit PATH] [DIR]"

        private static func value(_ arguments: [String], _ index: inout Int) throws -> String {
            guard index < arguments.count else { throw AgentKitError("--kit needs a folder") }
            index += 1
            return arguments[index - 1]
        }

        /// `[--claude] [--codex] [--copy] [--check] [--kit PATH] [DIR]` (neither agent flag means both).
        public static func parse(_ arguments: [String], currentDirectory: URL) throws -> Request {
            var request = Request(directory: currentDirectory)
            var claude = false
            var codex = false
            var directory: String?
            var index = 0
            while index < arguments.count {
                let word = arguments[index]
                index += 1
                switch word {
                case "--claude": claude = true
                case "--codex": codex = true
                case "--copy": request.copy = true
                case "--check": request.check = true
                case "--kit":
                    request.kit = try URL(fileURLWithPath: value(arguments, &index), relativeTo: currentDirectory)
                default:
                    guard !word.hasPrefix("-"), directory == nil else {
                        throw AgentKitError("Unknown argument: \(word). Usage: \(usage)")
                    }
                    directory = word
                }
            }
            if claude || codex { request.claude = claude; request.codex = codex }
            if let directory { request.directory = URL(fileURLWithPath: directory, relativeTo: currentDirectory) }
            request.directory = request.directory.standardizedFileURL
            request.kit = request.kit?.standardizedFileURL
            return request
        }
    }

    /// What `.bashcut/agent-kit.json` records.
    public struct Manifest: Codable, Sendable, Equatable {
        public var kit: String
        public var version: String
        public var mode: String
        public var date: String
        public var source: String
        public var skills: [String]
        public var targets: [String]
    }

    public struct Report: Sendable, Equatable {
        public var lines: [String] = []
        /// False when a check found no setup or drift.
        public var ok = true
        public var text: String { lines.joined(separator: "\n") }
    }

    public static let beginMarker = "<!-- bashcut-agent-kit:begin -->"
    public static let endMarker = "<!-- bashcut-agent-kit:end -->"
    static let tomlBegin = "# bashcut-agent-kit:begin"
    static let tomlEnd = "# bashcut-agent-kit:end"
    static let manifestPath = ".bashcut/agent-kit.json"
    static let copiedKit = ".bashcut/agent-kit"

    // MARK: Finding the kit

    /// The kit to set a folder up with: `explicit` (a checkout), else the newer of the app's kit and a downloaded
    /// release, copied to the stable `support/agent-kit` folder like the app does so the path survives updates.
    public static func resolveKit(
        explicit: URL?, resources: [URL], support: URL
    ) throws -> AgentKit {
        if let explicit {
            guard let kit = AgentKit(root: explicit, source: .folder) else {
                throw AgentKitError("\(explicit.path) is not an agent kit (needs .claude-plugin/plugin.json and skills/)")
            }
            return kit
        }
        let kits = resources.compactMap { AgentKit.locate(folder: nil, resources: $0, support: support) }
        // Without the app: a kit the app already installed in the support folder.
        let installed = AgentKit(root: support.appendingPathComponent("agent-kit", isDirectory: true), source: .bundled)
        guard let kit = kits.first ?? installed else {
            throw AgentKitError(
                "The BashCut agent kit is not installed. Install BashCut (it ships the kit), or pass --kit PATH to a checkout of bashcut-agent-kit.")
        }
        return try AgentKitInstall(support: support).stableRoot(for: kit)
    }

    // MARK: Init

    public static func initialize(
        _ request: Request, kit: AgentKit, date: Date = Date()
    ) throws -> Report {
        let manager = FileManager.default
        let folder = request.directory
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        var report = Report()
        let previous = readManifest(in: folder)
        let mode: Mode = request.copy ? .copy : .reference
        var kitRoot = kit.root
        var effective = kit
        if request.copy {
            effective = try copyKit(kit, into: folder)
            kitRoot = effective.root
            report.lines.append("Kit \(kit.version) copied to \(copiedKit)")
        } else if previous?.mode == Mode.copy.rawValue {
            try removeIfPresent(folder.appendingPathComponent(copiedKit))
        }

        if request.claude {
            try writeClaudeSettings(kit: effective, folder: folder, report: &report)
            if request.copy { try writeMCPJSON(folder: folder, report: &report) }
        }
        try writeInstructions(kit: effective, folder: folder, claude: request.claude, report: &report)
        if request.codex {
            try writeSkills(
                kit: effective, folder: folder, mode: mode, previous: previous, report: &report)
            try writeCodexConfig(kit: effective, folder: folder, report: &report)
        }
        try writeManifest(
            Manifest(
                kit: effective.name, version: effective.version, mode: mode.rawValue,
                date: ISO8601DateFormatter().string(from: date), source: kitRoot.path, skills: effective.skills,
                targets: [request.claude ? "claude" : nil, request.codex ? "codex" : nil].compactMap { $0 }),
            folder: folder)
        report.lines.append("Agent kit \(effective.version) (\(mode.rawValue)) set up in \(folder.path)")
        return report
    }

    // MARK: Check

    /// Compares the folder's recorded kit with `kit` (nil when none is installed).
    public static func check(_ request: Request, kit: AgentKit?) -> Report {
        var report = Report()
        guard let manifest = readManifest(in: request.directory) else {
            report.ok = false
            report.lines.append("No agent kit in \(request.directory.path); run `bashcut agent init`")
            return report
        }
        report.lines.append("Agent kit \(manifest.version) (\(manifest.mode)) in \(request.directory.path), set up \(manifest.date)")
        guard let kit else {
            report.lines.append("The BashCut agent kit is not installed, so drift cannot be checked")
            return report
        }
        if manifest.version != kit.version {
            report.ok = false
            report.lines.append("Drift: the folder has kit \(manifest.version), the installed kit is \(kit.version); run `bashcut agent init` again")
        }
        let skills = request.directory.appendingPathComponent(".agents/skills")
        if manifest.targets.contains("codex") {
            let missing = kit.skills.filter {
                !FileManager.default.fileExists(atPath: skills.appendingPathComponent(kit.linkName($0)).path)
            }
            if !missing.isEmpty {
                report.ok = false
                report.lines.append("Drift: \(missing.count) skill(s) missing or broken in .agents/skills: \(missing.joined(separator: ", "))")
            }
            let added = Set(kit.skills).subtracting(manifest.skills)
            if !added.isEmpty, manifest.version == kit.version {
                report.ok = false
                report.lines.append("Drift: the kit has skills the folder lacks: \(added.sorted().joined(separator: ", "))")
            }
        }
        if report.ok { report.lines.append("Up to date") }
        return report
    }

    static func readManifest(in folder: URL) -> Manifest? {
        guard let data = FileManager.default.contents(atPath: folder.appendingPathComponent(manifestPath).path) else { return nil }
        do {
            return try JSONDecoder().decode(Manifest.self, from: data)
        } catch {
            return nil  // an unreadable manifest counts as a folder never set up; it is rewritten
        }
    }

    private static func removeIfPresent(_ url: URL) throws {
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }

    /// The text of `url`, or "" when the file does not exist; a file that exists but cannot be read throws.
    private static func readText(_ url: URL) throws -> String {
        guard FileManager.default.fileExists(atPath: url.path) else { return "" }
        return try String(contentsOf: url, encoding: .utf8)
    }

    private static func writeManifest(_ manifest: Manifest, folder: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let url = folder.appendingPathComponent(manifestPath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (encoder.encode(manifest) + Data([10])).write(to: url, options: .atomic)
    }

    // MARK: Pieces

    private static func copyKit(_ kit: AgentKit, into folder: URL) throws -> AgentKit {
        let manager = FileManager.default
        let destination = folder.appendingPathComponent(copiedKit, isDirectory: true)
        let staging = folder.appendingPathComponent(".bashcut/.agent-kit-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: staging.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer {
            // Gone after a successful move; a leftover temp folder is only clutter, so a failure here is not worth failing for.
            do { try removeIfPresent(staging) } catch {}
        }
        try manager.copyItem(at: kit.root, to: staging)
        for junk in [".git", ".github", "tests", "dist"] { try removeIfPresent(staging.appendingPathComponent(junk)) }
        if manager.fileExists(atPath: destination.path) {
            _ = try manager.replaceItemAt(destination, withItemAt: staging)
        } else {
            try manager.moveItem(at: staging, to: destination)
        }
        guard let copy = AgentKit(root: destination, source: .folder) else {
            throw AgentKitError("The agent kit could not be copied to \(destination.path)")
        }
        return copy
    }

    /// Reads a JSON object file; nil when it is absent, an error when it exists but is not an object (never clobbered).
    private static func readObject(_ url: URL) throws -> [String: Any]? {
        guard let data = FileManager.default.contents(atPath: url.path) else { return nil }
        if data.allSatisfy({ " \n\t\r".utf8.contains($0) }) { return [:] }
        let parsed: Any?
        do { parsed = try JSONSerialization.jsonObject(with: data) } catch { parsed = nil }
        guard let object = parsed as? [String: Any] else {
            throw AgentKitError("\(url.path) is not a JSON object; fix or remove it, then run again")
        }
        return object
    }

    private static func writeObject(_ object: [String: Any], to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONSerialization.data(
            withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try (data + Data([10])).write(to: url, options: .atomic)
    }

    private static func writeClaudeSettings(kit: AgentKit, folder: URL, report: inout Report) throws {
        let url = folder.appendingPathComponent(".claude/settings.json")
        var settings = try readObject(url) ?? [:]
        var marketplaces = settings["extraKnownMarketplaces"] as? [String: Any] ?? [:]
        marketplaces[AgentKitSetup.marketplace] = ["source": ["source": "directory", "path": kit.root.path]]
        settings["extraKnownMarketplaces"] = marketplaces
        var plugins = settings["enabledPlugins"] as? [String: Any] ?? [:]
        plugins[AgentKitSetup.claudePlugin(for: kit)] = true
        settings["enabledPlugins"] = plugins
        try writeObject(settings, to: url)
        report.lines.append("Claude Code: .claude/settings.json enables \(AgentKitSetup.claudePlugin(for: kit))")
    }

    private static func writeMCPJSON(folder: URL, report: inout Report) throws {
        let url = folder.appendingPathComponent(".mcp.json")
        var config = try readObject(url) ?? [:]
        var servers = config["mcpServers"] as? [String: Any] ?? [:]
        servers["bashcut"] = ["command": "\(copiedKit)/scripts/bashcut-mcp.sh"]
        config["mcpServers"] = servers
        try writeObject(config, to: url)
        report.lines.append("Claude Code: .mcp.json runs the copied kit's MCP server")
    }

    /// Text of `file` with the managed block (`begin`…`end`) set to `block`; the rest is untouched. Appended when absent.
    static func replacingBlock(in text: String, begin: String, end: String, with block: String) -> String {
        let managed = "\(begin)\n\(block)\n\(end)"
        if let start = text.range(of: begin), let finish = text.range(of: end, range: start.upperBound..<text.endIndex) {
            return text.replacingCharacters(in: start.lowerBound..<finish.upperBound, with: managed)
        }
        if text.isEmpty { return managed + "\n" }
        return text + (text.hasSuffix("\n") ? "\n" : "\n\n") + managed + "\n"
    }

    private static func writeInstructions(kit: AgentKit, folder: URL, claude: Bool, report: inout Report) throws {
        let block = """
            ## BashCut agent kit

            This folder is set up for video editing with BashCut. Start with the `\(kit.name):edit-workflow` skill
            (`\(kit.linkName("edit-workflow"))` in Codex) and follow it from the brief to the export. Skills, the BashCut MCP
            server and `bashcut` CLI commands come from the agent kit \(kit.version).
            """
        let agents = folder.appendingPathComponent("AGENTS.md")
        let current = try readText(agents)
        let updated = replacingBlock(in: current, begin: beginMarker, end: endMarker, with: block)
        if updated != current { try updated.write(to: agents, atomically: true, encoding: .utf8) }
        report.lines.append("AGENTS.md: managed block \(current.contains(beginMarker) ? "refreshed" : "added")")
        guard claude else { return }
        let claudeFile = folder.appendingPathComponent("CLAUDE.md")
        if !FileManager.default.fileExists(atPath: claudeFile.path) {
            try "@AGENTS.md\n".write(to: claudeFile, atomically: true, encoding: .utf8)
            report.lines.append("CLAUDE.md: created with @AGENTS.md")
        }
    }

    private static func writeSkills(
        kit: AgentKit, folder: URL, mode: Mode, previous: Manifest?, report: inout Report
    ) throws {
        let manager = FileManager.default
        let skills = folder.appendingPathComponent(".agents/skills", isDirectory: true)
        if mode == .reference, previous?.mode == Mode.copy.rawValue {
            for name in previous?.skills.map(kit.linkName) ?? [] {
                let target = skills.appendingPathComponent(name)
                if !AgentKitInstall.isLink(target), manager.fileExists(atPath: target.path) {
                    try manager.removeItem(at: target)
                }
            }
        }
        if mode == .reference {
            let linked = try AgentKitInstall.linkSkills(of: kit, into: skills)
            let skipped = kit.skills.count - linked.count
            report.lines.append(
                "Codex: \(linked.count) skills linked in .agents/skills"
                    + (skipped > 0 ? "; \(skipped) skipped because a folder with that name is not a link" : ""))
            return
        }
        try manager.createDirectory(at: skills, withIntermediateDirectories: true)
        let ours = Set(previous?.mode == Mode.copy.rawValue ? previous?.skills.map(kit.linkName) ?? [] : [])
        var copied = 0
        for skill in kit.skills {
            let name = kit.linkName(skill)
            let target = skills.appendingPathComponent(name)
            if AgentKitInstall.isLink(target) {
                try manager.removeItem(at: target)
            } else if manager.fileExists(atPath: target.path) {
                guard ours.contains(name) else { continue }
                try manager.removeItem(at: target)
            }
            try manager.copyItem(at: kit.skillsFolder.appendingPathComponent(skill), to: target)
            copied += 1
        }
        report.lines.append("Codex: \(copied) skills copied to .agents/skills")
    }

    private static func shellQuoted(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func tomlString(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    private static func writeCodexConfig(kit: AgentKit, folder: URL, report: inout Report) throws {
        let launcher = kit.root.appendingPathComponent("scripts/bashcut-mcp.sh").path
        let url = folder.appendingPathComponent(".codex/config.toml")
        let current = try readText(url)
        let block = "[mcp_servers.bashcut]\ncommand = \(tomlString(launcher))"
        let owned = current.contains(tomlBegin)
        if !owned, current.contains("[mcp_servers.bashcut]") {
            report.lines.append("Codex: .codex/config.toml already defines [mcp_servers.bashcut]; left as it is")
            return
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let updated = replacingBlock(in: current, begin: tomlBegin, end: tomlEnd, with: block)
        if updated != current { try updated.write(to: url, atomically: true, encoding: .utf8) }
        report.lines.append(
            "Codex: .codex/config.toml registers the MCP server (project config needs a trusted project; "
                + "otherwise run: codex mcp add bashcut -- \(shellQuoted(launcher)))")
    }
}
