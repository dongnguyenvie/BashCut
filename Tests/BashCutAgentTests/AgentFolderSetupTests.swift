import Foundation
import Testing

@testable import BashCutAgent

struct AgentFolderSetupTests {
    private func temporaryFolder() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root.standardizedFileURL
    }

    private func makeKit(at root: URL, version: String = "1.0.0", skills: [String] = ["edit-workflow", "audio-mix"]) throws -> AgentKit {
        let manager = FileManager.default
        try manager.createDirectory(at: root.appendingPathComponent(".claude-plugin"), withIntermediateDirectories: true)
        try Data(#"{"name":"bc","version":"\#(version)"}"#.utf8).write(to: root.appendingPathComponent(".claude-plugin/plugin.json"))
        try manager.createDirectory(at: root.appendingPathComponent("scripts"), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: root.appendingPathComponent("scripts/bashcut-mcp.sh"))
        for name in skills {
            let folder = root.appendingPathComponent("skills/\(name)", isDirectory: true)
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("---\nname: \(name)\n---\n".utf8).write(to: folder.appendingPathComponent("SKILL.md"))
        }
        return try #require(AgentKit(root: root, source: .folder))
    }

    private func json(_ url: URL) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    @Test("A fresh init writes settings, instructions, skill links, Codex config and the manifest")
    func fresh() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let kit = try makeKit(at: root.appendingPathComponent("kit"))
        let folder = root.appendingPathComponent("project")
        let report = try AgentFolderSetup.initialize(AgentFolderSetup.Request(directory: folder), kit: kit)
        #expect(report.ok)
        let settings = try json(folder.appendingPathComponent(".claude/settings.json"))
        #expect((settings["enabledPlugins"] as? [String: Bool])?["bc@bashcut-agent-kit"] == true)
        let source = ((settings["extraKnownMarketplaces"] as? [String: Any])?["bashcut-agent-kit"] as? [String: Any])?["source"]
        #expect((source as? [String: String])?["path"] == kit.root.path)
        let agents = try String(contentsOf: folder.appendingPathComponent("AGENTS.md"), encoding: .utf8)
        #expect(agents.contains(AgentFolderSetup.beginMarker) && agents.contains("bc:edit-workflow"))
        #expect(try String(contentsOf: folder.appendingPathComponent("CLAUDE.md"), encoding: .utf8) == "@AGENTS.md\n")
        let link = folder.appendingPathComponent(".agents/skills/bc-audio-mix")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == kit.skillsFolder.appendingPathComponent("audio-mix").path)
        let toml = try String(contentsOf: folder.appendingPathComponent(".codex/config.toml"), encoding: .utf8)
        #expect(toml.contains("[mcp_servers.bashcut]") && toml.contains(kit.root.path + "/scripts/bashcut-mcp.sh"))
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent(".mcp.json").path))
        let manifest = try #require(AgentFolderSetup.readManifest(in: folder))
        #expect(manifest.version == "1.0.0" && manifest.mode == "reference")
    }

    @Test("A re-run is idempotent and keeps edits outside the markers")
    func rerun() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let kit = try makeKit(at: root.appendingPathComponent("kit"))
        let folder = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "# Mine\n\nKeep this.\n".write(to: folder.appendingPathComponent("AGENTS.md"), atomically: true, encoding: .utf8)
        try "@something-else\n".write(to: folder.appendingPathComponent("CLAUDE.md"), atomically: true, encoding: .utf8)
        let request = AgentFolderSetup.Request(directory: folder)
        _ = try AgentFolderSetup.initialize(request, kit: kit)
        let first = try String(contentsOf: folder.appendingPathComponent("AGENTS.md"), encoding: .utf8)
        try (first + "\nAdded later.\n").write(to: folder.appendingPathComponent("AGENTS.md"), atomically: true, encoding: .utf8)
        let newer = try makeKit(at: root.appendingPathComponent("kit2"), version: "2.0.0")
        _ = try AgentFolderSetup.initialize(request, kit: kit)
        let second = try String(contentsOf: folder.appendingPathComponent("AGENTS.md"), encoding: .utf8)
        #expect(second == first + "\nAdded later.\n")
        #expect(second.components(separatedBy: AgentFolderSetup.beginMarker).count == 2)
        #expect(second.hasPrefix("# Mine\n\nKeep this.\n"))
        #expect(try String(contentsOf: folder.appendingPathComponent("CLAUDE.md"), encoding: .utf8) == "@something-else\n")
        _ = try AgentFolderSetup.initialize(request, kit: newer)
        let third = try String(contentsOf: folder.appendingPathComponent("AGENTS.md"), encoding: .utf8)
        #expect(third.contains("kit 2.0.0") && third.contains("Added later.") && third.contains("# Mine"))
        let toml = try String(contentsOf: folder.appendingPathComponent(".codex/config.toml"), encoding: .utf8)
        #expect(toml.components(separatedBy: "[mcp_servers.bashcut]").count == 2 && toml.contains(newer.root.path))
    }

    @Test("Settings merge into an existing settings.json and a Codex server the user wrote stays")
    func merge() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let kit = try makeKit(at: root.appendingPathComponent("kit"))
        let folder = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent(".codex"), withIntermediateDirectories: true)
        try Data(#"{"model":"opus","enabledPlugins":{"x@y":true},"extraKnownMarketplaces":{"y":{"source":{"source":"github","repo":"a/b"}}}}"#.utf8)
            .write(to: folder.appendingPathComponent(".claude/settings.json"))
        let mine = "[mcp_servers.bashcut]\ncommand = \"/mine\"\n"
        try mine.write(to: folder.appendingPathComponent(".codex/config.toml"), atomically: true, encoding: .utf8)
        _ = try AgentFolderSetup.initialize(AgentFolderSetup.Request(directory: folder), kit: kit)
        let settings = try json(folder.appendingPathComponent(".claude/settings.json"))
        #expect(settings["model"] as? String == "opus")
        let plugins = try #require(settings["enabledPlugins"] as? [String: Bool])
        #expect(plugins["x@y"] == true && plugins["bc@bashcut-agent-kit"] == true)
        let markets = try #require(settings["extraKnownMarketplaces"] as? [String: Any])
        #expect(markets["y"] != nil && markets["bashcut-agent-kit"] != nil)
        #expect(try String(contentsOf: folder.appendingPathComponent(".codex/config.toml"), encoding: .utf8) == mine)
    }

    @Test("A settings.json that is not JSON is never overwritten")
    func brokenSettings() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let kit = try makeKit(at: root.appendingPathComponent("kit"))
        let folder = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(".claude/settings.json")
        try "{ not json".write(to: url, atomically: true, encoding: .utf8)
        #expect(throws: AgentKitError.self) {
            try AgentFolderSetup.initialize(AgentFolderSetup.Request(directory: folder), kit: kit)
        }
        #expect(try String(contentsOf: url, encoding: .utf8) == "{ not json")
    }

    @Test("--copy copies the kit and skills, writes .mcp.json, and switching back to reference relinks")
    func copyMode() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let kit = try makeKit(at: root.appendingPathComponent("kit"))
        let folder = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"mcpServers":{"other":{"command":"x"}}}"#.utf8).write(to: folder.appendingPathComponent(".mcp.json"))
        var request = AgentFolderSetup.Request(directory: folder)
        request.copy = true
        _ = try AgentFolderSetup.initialize(request, kit: kit)
        let skill = folder.appendingPathComponent(".agents/skills/bc-edit-workflow")
        #expect(FileManager.default.fileExists(atPath: skill.appendingPathComponent("SKILL.md").path))
        #expect(!AgentKitInstall.isLink(skill))
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent(".bashcut/agent-kit/scripts/bashcut-mcp.sh").path))
        let servers = try #require(try json(folder.appendingPathComponent(".mcp.json"))["mcpServers"] as? [String: Any])
        #expect(servers["other"] != nil && servers["bashcut"] != nil)
        let settings = try json(folder.appendingPathComponent(".claude/settings.json"))
        let source = ((settings["extraKnownMarketplaces"] as? [String: Any])?["bashcut-agent-kit"] as? [String: Any])?["source"]
        #expect((source as? [String: String])?["path"] == folder.appendingPathComponent(".bashcut/agent-kit").path)
        #expect(AgentFolderSetup.readManifest(in: folder)?.mode == "copy")
        _ = try AgentFolderSetup.initialize(request, kit: kit)  // copy re-run
        request.copy = false
        _ = try AgentFolderSetup.initialize(request, kit: kit)
        #expect(AgentKitInstall.isLink(skill))
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent(".bashcut/agent-kit").path))
    }

    @Test("--claude or --codex alone writes only that agent's files")
    func targets() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let kit = try makeKit(at: root.appendingPathComponent("kit"))
        let folder = root.appendingPathComponent("project")
        let request = try AgentFolderSetup.Request.parse(["--codex", "project"], currentDirectory: root)
        #expect(request.directory == folder && !request.claude && request.codex)
        _ = try AgentFolderSetup.initialize(request, kit: kit)
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent(".claude").path))
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("CLAUDE.md").path))
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent(".codex/config.toml").path))
        #expect(throws: AgentKitError.self) { try AgentFolderSetup.Request.parse(["--bogus"], currentDirectory: root) }
    }

    @Test("--check reports no setup, a current folder and version or skill drift")
    func drift() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let kit = try makeKit(at: root.appendingPathComponent("kit"))
        let folder = root.appendingPathComponent("project")
        let request = AgentFolderSetup.Request(directory: folder)
        #expect(!AgentFolderSetup.check(request, kit: kit).ok)
        _ = try AgentFolderSetup.initialize(request, kit: kit)
        #expect(AgentFolderSetup.check(request, kit: kit).ok)
        #expect(AgentFolderSetup.check(request, kit: nil).ok)
        let newer = try makeKit(at: root.appendingPathComponent("kit2"), version: "1.1.0")
        let drifted = AgentFolderSetup.check(request, kit: newer)
        #expect(!drifted.ok && drifted.text.contains("1.0.0") && drifted.text.contains("1.1.0"))
        try FileManager.default.removeItem(at: folder.appendingPathComponent(".agents/skills/bc-audio-mix"))
        #expect(AgentFolderSetup.check(request, kit: kit).text.contains("audio-mix"))
    }

    @Test("Resolving a kit: --kit wins, a missing kit explains how to install, an app kit is made stable")
    func resolve() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let support = root.appendingPathComponent("support")
        #expect(throws: AgentKitError.self) { try AgentFolderSetup.resolveKit(explicit: root, resources: [], support: support) }
        do { _ = try AgentFolderSetup.resolveKit(explicit: nil, resources: [root], support: support) } catch {
            #expect(error.localizedDescription.contains("--kit"))
        }
        let resources = root.appendingPathComponent("Resources")
        _ = try makeKit(at: resources.appendingPathComponent("AgentKit"))
        let kit = try AgentFolderSetup.resolveKit(explicit: nil, resources: [root, resources], support: support)
        #expect(kit.root == support.appendingPathComponent("agent-kit").standardizedFileURL)
    }
}
