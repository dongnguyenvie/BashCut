import ArgumentParser
import BashCutAgent
import BashCutAutomation
import BashCutProject
import Foundation

@main struct BashCutCLI: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "bashcut", abstract: "Control the running BashCut editor.",
        discussion: CommandLineParser.help + "\n\nAdd --format text to print text results without JSON quoting."
            + "\n\nbashcut --offline [--project PATH] [--allow METHODS] [--allow-overwrite] <group> <command> reads the saved "
            + "project without the app ("
            + ProjectReads.offlineMethods.sorted().joined(separator: ", ") + ").")

    @Argument(parsing: .captureForPassthrough, help: "<group> <command> [arguments], for example: timeline get")
    var words: [String] = []

    /// Runs `--offline` reads and the `--version` alias; false when `words` is neither.
    private func runAlias() throws -> Bool {
        // `bashcut --offline [--project PATH] …` (#755): reads the saved project in this process, no app.
        if let offline = try OfflineOptions(words) {
            var command = self
            command.words = offline.words
            try command.runOffline(projectOption: offline.project, headless: offline.headless)
            return true
        }
        // `bashcut --version` (what agents try first) is `bashcut app version`.
        guard words == ["--version"] || words == ["-V"] else { return false }
        var alias = self
        alias.words = ["app", "version"]
        try alias.run()
        return true
    }

    func run() throws {
        if try runAlias() { return }
        // `bashcut timeline --help` or `bashcut help timeline`: that group's commands only.
        let asked = words.first == "help" ? Array(words.dropFirst()) : words.filter { $0 != "--help" && $0 != "-h" }
        if asked.count == 1, words.count == 2, let help = CommandLineParser.groupHelp(asked[0]) {
            FileHandle.standardOutput.write(Data((help + "\n").utf8))
            return
        }
        if words.first == "help", words.count > 1 {
            guard let spec = CommandCatalog.specs.first(where: { $0.cliWords == Array(words.dropFirst()) }) else {
                throw report(RPCFailure(-32602, "Unknown command: \(words.dropFirst().joined(separator: " "))"))
            }
            FileHandle.standardOutput.write(Data((CommandReference.entry(spec).joined(separator: "\n") + "\n").utf8))
            return
        }
        if words.isEmpty || ["help", "-h", "--help"].contains(words[0]) { throw CleanExit.helpRequest(self) }
        // `bashcut <group> <command> --help` prints that command's reference, like `bashcut help <group> <command>`.
        if words.prefix(while: { $0 != "--" }).contains(where: { $0 == "--help" || $0 == "-h" }),
            let spec = CommandCatalog.specs.first(where: { words.starts(with: $0.cliWords) }) {
            FileHandle.standardOutput.write(Data((CommandReference.entry(spec).joined(separator: "\n") + "\n").utf8))
            return
        }
        if try runLocally() { return }
        defer { DebugLog.flush() }
        let invocation: CommandLineParser.Invocation
        do { invocation = try CommandLineParser.parse(words) } catch {
            DebugLog.error(.cli, "command parsing failed", error: error)
            throw report(RPCFailure.from(error, fallbackCode: -32602))
        }
        DebugLog.write(.cli, "call \(invocation.spec.name)")
        let response: RPCResponse
        do {
            response = try UnixRPCClient.call(
                RPCRequest(
                    method: invocation.spec.name, params: invocation.params,
                    token: AutomationPaths.sessionToken()))
        } catch {
            DebugLog.error(.cli, "command failed", item: invocation.spec.name, error: error)
            throw report(RPCFailure.from(error))
        }
        try write(response, format: invocation.format)
        let status = CommandCatalog.exitStatus(method: invocation.spec.name, result: response.result)
        if status != 0 { throw ExitCode(status) }
    }

    /// `bashcut --offline`: parses the command as usual, then answers it from the saved project file.
    private func runOffline(projectOption: String?, headless: [String]) throws {
        defer { DebugLog.flush() }
        if words.isEmpty || ["help", "-h", "--help"].contains(words[0]) { throw CleanExit.helpRequest(self) }
        let result: JSONValue
        let invocation: CommandLineParser.Invocation
        do {
            invocation = try CommandLineParser.parse(words)
            DebugLog.write(.cli, "offline call \(invocation.spec.name)")
            let route = OfflineReads.route(invocation.spec.name, params: invocation.params)
            if route == .projectless {
                guard projectOption == nil else {
                    throw RPCFailure(-32602, "\(invocation.spec.name) takes no --project: it runs without one")
                }
                throw ExitCode(try forwardToHeadless(invocation, file: nil, flags: headless))
            }
            let file = try OfflineReads.projectFile(option: projectOption)
            switch route {
            case .local:
                result = try OfflineReads.run(invocation.spec.name, params: invocation.params, file: file)
            case .headless:
                throw ExitCode(try forwardToHeadless(invocation, file: file, flags: headless))
            case .app, .projectless:
                throw CommandRegistry.hostUnsupported(invocation.spec.name)
            }
        } catch let code as ExitCode {
            throw code
        } catch {
            DebugLog.error(.cli, "offline command failed", error: error)
            throw report(RPCFailure.from(error, fallbackCode: -32602))
        }
        try write(RPCResponse(id: .null, result: result), format: invocation.format)
        let status = CommandCatalog.exitStatus(method: invocation.spec.name, result: result)
        if status != 0 { throw ExitCode(status) }
    }

    /// Claude Code's AskUserQuestion hook (`ClaudeHook`): asks in the app and prints the answers, or prints nothing
    /// (exit 0) so Claude asks in the terminal, whatever goes wrong.
    private func hook() {
        defer { DebugLog.flush() }
        guard let questions = ClaudeHook.questions(hookInput: FileHandle.standardInput.readDataToEndOfFile())
        else { return }
        do {
            let response = try UnixRPCClient.call(
                RPCRequest(
                    method: "agent.ask", params: ["questions": .array(questions)], token: AutomationPaths.sessionToken()))
            guard let output = ClaudeHook.output(questions: questions, result: response.result ?? .null) else { return }
            FileHandle.standardOutput.write(output + Data([10]))
        } catch {
            DebugLog.write(.cli, "agent.ask hook fell back to the terminal")
        }
    }

    /// The commands that never call the app: the Claude hook and `agent init`. False for everything else.
    private func runLocally() throws -> Bool {
        if words == ClaudeHook.words {
            hook()
            return true
        }
        guard words.starts(with: ["agent", "init"]) else { return false }
        try agentInit(Array(words.dropFirst(2)))
        return true
    }

    /// `bashcut agent init`: sets a folder up for agents locally, with no app or socket (`AgentFolderSetup`).
    private func agentInit(_ arguments: [String]) throws {
        func fail(_ message: String) -> ExitCode {
            FileHandle.standardError.write(Data((message + "\n").utf8))
            return ExitCode(1)
        }
        do {
            let here = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            let request = try AgentFolderSetup.Request.parse(arguments, currentDirectory: here)
            let support = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/BashCut", isDirectory: true)
            let kit = Result { try AgentFolderSetup.resolveKit(explicit: request.kit, resources: Self.appResources(), support: support) }
            let result = request.check
                ? AgentFolderSetup.check(request, kit: { if case .success(let found) = kit { found } else { nil } }())
                : try AgentFolderSetup.initialize(request, kit: kit.get())
            FileHandle.standardOutput.write(Data((result.text + "\n").utf8))
            if !result.ok { throw ExitCode(1) }
        } catch let code as ExitCode {
            throw code
        } catch {
            throw fail(error.localizedDescription)
        }
    }

    /// Runs a session command in a one-shot `bashcut-headless run` next to this executable (spec 15 §3.2), or with no
    /// `file` a batch command or project create in `bashcut-headless batch` / `create` (#758), which prints the result
    /// itself, and returns its exit status.
    private func forwardToHeadless(_ invocation: CommandLineParser.Invocation, file: URL?, flags: [String]) throws -> Int32 {
        let me = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).resolvingSymlinksInPath()
        let tool = me.deletingLastPathComponent().appendingPathComponent("bashcut-headless")
        guard FileManager.default.isExecutableFile(atPath: tool.path) else {
            throw RPCFailure(-32000, "\(invocation.spec.name) needs bashcut-headless next to \(me.path), or the running app")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let params = String(bytes: try encoder.encode(JSONValue.object(invocation.params)), encoding: .utf8) ?? "{}"
        let process = Process()
        process.executableURL = tool
        let method = invocation.spec.name
        if let file {
            process.arguments = ["run", "--project", file.path, "--format", invocation.format] + flags + [method, params]
        } else if method == "project.create" {
            process.arguments = ["create", "--format", invocation.format, params]
        } else {
            process.arguments = ["batch", "--format", invocation.format] + flags + [method, params]
        }
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    /// The `Contents/Resources` folders of the app this tool ships in, then of an installed app.
    private static func appResources() -> [URL] {
        var folders: [URL] = []
        var url = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        while url.path != "/" {
            if url.pathExtension == "app" { folders.append(url.appendingPathComponent("Contents/Resources")) }
            url.deleteLastPathComponent()
        }
        folders.append(URL(fileURLWithPath: "/Applications/BashCut.app/Contents/Resources"))
        return folders
    }

    private func report(_ failure: RPCFailure) -> ExitCode {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        if var data = try? encoder.encode(failure.typed.payload) {
            data.append(10)
            FileHandle.standardError.write(data)
        }
        return ExitCode(failure.exitStatus)
    }

    private func write(_ response: RPCResponse, format: String) throws {
        if format == "text", let text = response.result?.string {
            FileHandle.standardOutput.write(Data((text + "\n").utf8))
            return
        }
        let encoder = JSONEncoder()
        // Pretty in a terminal; compact when read by a program or an agent, where indentation only costs tokens.
        encoder.outputFormatting = isatty(STDOUT_FILENO) == 1
            ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes] : [.sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(response.result ?? .null)
        data.append(10)
        FileHandle.standardOutput.write(data)
    }
}

/// The leading `--offline`, `--project PATH` (or `--project=PATH`), `--allow LIST` and `--allow-overwrite` words, in
/// any order before the command.
private struct OfflineOptions {
    var project: String?
    /// `--allow METHOD[,…]` and `--allow-overwrite`, passed on to `bashcut-headless`.
    var headless: [String] = []
    var words: [String]

    /// Nil when the words do not start with `--offline` (a leading `--project` alone is not offline mode).
    init?(_ all: [String]) throws {
        var offline = false
        var rest = all[...]
        while let word = rest.first {
            if word == "--offline" {
                offline = true
                rest = rest.dropFirst()
            } else if word == "--project" {
                guard rest.count > 1 else { throw ValidationError("--project needs a path") }
                project = rest[rest.index(after: rest.startIndex)]
                rest = rest.dropFirst(2)
            } else if word.hasPrefix("--project=") {
                project = String(word.dropFirst("--project=".count))
                rest = rest.dropFirst()
            } else if word == "--allow" {
                // Spec 15 §5: forwarded to bashcut-headless, which checks the list.
                guard rest.count > 1 else { throw ValidationError("--allow needs a method list") }
                headless += ["--allow", rest[rest.index(after: rest.startIndex)]]
                rest = rest.dropFirst(2)
            } else if word.hasPrefix("--allow=") {
                headless += ["--allow", String(word.dropFirst("--allow=".count))]
                rest = rest.dropFirst()
            } else if word == "--allow-overwrite" {
                headless.append(word)
                rest = rest.dropFirst()
            } else {
                break
            }
        }
        guard offline else { return nil }
        words = Array(rest)
    }
}
