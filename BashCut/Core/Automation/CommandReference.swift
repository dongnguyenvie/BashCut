import BashCutProject
import Foundation

/// `docs/reference/commands.md`, generated from `CommandCatalog` so the published list of CLI commands and MCP
/// tools can never miss one. `scripts/update-commands.sh` rewrites it; `CommandReferenceTests` fails when stale.
public enum CommandReference {
    public static func markdown(_ specs: [CommandSpec] = CommandCatalog.specs) -> String {
        var lines = [
            "# Command reference",
            "",
            "<!-- Generated from CommandCatalog by scripts/update-commands.sh. Do not edit by hand. -->",
            "",
            "Every automation command, \(specs.count) in all. Each is the same command on the CLI (`bashcut …`), as an",
            "MCP tool (`bashcut_<group>_<command>`, same parameter names as JSON-RPC) and over the socket. Modes and",
            "approval are explained in the [automation guide](../guides/automation.md#permission-modes).",
            "",
            "Commands marked **Offline: yes** also run without the app as `bashcut --offline [--project PATH] …`, reading",
            "the saved project file ([offline reads](../guides/automation.md#offline-reads)).",
        ]
        var groups: [String] = []
        for spec in specs where !groups.contains(spec.cliWords[0]) { groups.append(spec.cliWords[0]) }
        for group in groups {
            lines += ["", "## \(group)"]
            for spec in specs where spec.cliWords[0] == group {
                lines += ["", "### `\(spec.usage)`", ""] + entry(spec).dropFirst(2)
            }
        }
        lines += ["", "## Local commands", "",
            "These run inside the `bashcut` tool itself: no running app, no socket, no MCP tool.", ""]
        for command in localCommands {
            lines += ["### `\(command.usage)`", "", command.summary, "", "- Mode: local · Runs: immediately, no app needed"]
            for flag in command.flags { lines.append("- `\(flag.name)`: \(flag.summary)") }
            lines.append("")
        }
        lines.removeLast()
        return lines.joined(separator: "\n") + "\n"
    }

    /// A subcommand the CLI runs without the app. `usage` must equal the one the implementation prints
    /// (a test compares it), so the reference cannot drift.
    public struct LocalCommand: Sendable {
        public let usage: String
        public let summary: String
        public let flags: [(name: String, summary: String)]
    }

    public static let localCommands: [LocalCommand] = [
        LocalCommand(
            usage: "bashcut agent init [--claude] [--codex] [--copy] [--check] [--kit PATH] [DIR]",
            summary: "Set a folder up for coding agents (instructions file, skills, MCP config) from the agent kit, "
                + "without the app. DIR defaults to the current folder.",
            flags: [
                ("--claude", "set up Claude Code only (neither agent flag means both)"),
                ("--codex", "set up Codex only"),
                ("--copy", "copy the kit's skills into the folder instead of referencing the installed kit"),
                ("--check", "only report whether the folder is set up and current; change nothing"),
                ("--kit PATH", "use the agent kit in this folder instead of the one shipped with the app"),
                ("DIR", "the folder to set up"),
            ])
    ]

    /// One command: usage, description, mode and parameters (`bashcut help GROUP COMMAND` prints it).
    public static func entry(_ spec: CommandSpec) -> [String] {
        var lines = [spec.usage, "", spec.summary, ""]
        let offline = ProjectReads.offlineMethods.contains(spec.name) ? " · Offline: yes" : ""
        lines.append(
            "- Mode: \(spec.mode.rawValue) · Runs: \(runs(spec.execution)) · MCP: `\(spec.mcpToolName)`\(offline)")
        for parameter in spec.parameters {
            lines.append("- `\(parameter.name)`: \(details(parameter)). \(parameter.summary)")
        }
        return lines
    }

    private static func runs(_ execution: CommandSpec.Execution) -> String {
        switch execution {
        case .immediate: "immediately"
        case .job: "as a background job (`jobs wait` until it ends)"
        case .approval: "after the user approves in the app"
        }
    }

    private static func details(_ parameter: CommandParameter) -> String {
        var parts = [parameter.kind.rawValue + (parameter.required ? ", required" : "")]
        if let choices = parameter.choices { parts.append("one of " + choices.joined(separator: ", ")) }
        switch (parameter.minimum, parameter.maximum) {
        case (let low?, let high?): parts.append("\(low)…\(high)")
        case (let low?, nil): parts.append("≥ \(low)")
        case (nil, let high?): parts.append("≤ \(high)")
        case (nil, nil): break
        }
        if let range = parameter.range { parts.append("\(number(range.lowerBound))…\(number(range.upperBound))") }
        if let value = parameter.defaultValue, let data = try? JSONEncoder().encode(value),
            let text = String(data: data, encoding: .utf8)
        {
            parts.append("default \(text)")
        }
        if parameter.isPath { parts.append("path") }
        return parts.joined(separator: ", ")
    }

    private static func number(_ value: Double) -> String {
        value.rounded() == value && abs(value) < 1e15 ? String(Int(value)) : String(value)
    }
}
