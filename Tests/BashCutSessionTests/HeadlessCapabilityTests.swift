import BashCutAutomation
import BashCutEngine
import BashCutPlugin
import BashCutPlugins
import BashCutProject
import BashCutStorage
import BashCutTestSupport
import Foundation
import Testing

@testable import BashCutSession

/// Capability jobs in a headless session (spec 15 §7.1 step 6): a provider command fails with `capability_missing`
/// when no plugin serves it and runs as a job with a test provider plugin. The plugins are shell scripts in a
/// temporary folder; nothing reads the user's catalog, models or network.
@MainActor struct HeadlessCapabilityTests {
    private struct Sandbox {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bashcut-capability-" + UUID().uuidString)
        var project: URL { root.appendingPathComponent("project", isDirectory: true) }
        var file: URL { project.appendingPathComponent(ProjectStorage.projectFileName) }
        var service: CapabilityService {
            CapabilityService(
                roots: PluginRoots(user: root.appendingPathComponent("user"), bundled: nil),
                transport: PluginProcessRunner(timeout: 10), healthTransport: PluginProcessRunner(timeout: 5))
        }

        /// A project with one audio media item on the timeline.
        init() throws {
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
            try TestFixtures.writeTone(to: project.appendingPathComponent("voice.wav"), seconds: 1)
            let fps = FrameRate()
            var value = Project(name: "Capabilities")
            value.media = [Media(fields: [
                "id": .string("m"), "path": .string("voice.wav"), "kind": .string("audio"), "fps": fps.json,
                "frames": .integer(30), "hasAudio": .bool(true),
            ])]
            try value.data().write(to: file)
        }

        /// A `captions.transcribe` provider that answers one caption and its words.
        func addCaptionsProvider() throws {
            let directory = project.appendingPathComponent(".bashcut/plugins/test.captions", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let script = """
                #!/bin/sh
                input=$(cat)
                id=$(printf '%s' "$input" | sed -E 's/.*"id":"([^"]+)".*/\\1/')
                out=$(printf '%s' "$input" | sed -E 's/.*"outputDirectory":"([^"]+)".*/\\1/' | sed 's#\\\\/#/#g')
                printf '1\\n00:00:00,000 --> 00:00:00,900\\nXin chào\\n' > "$out/captions.srt"
                printf '[{"text":"Xin","start":0.1,"end":0.4},{"text":"chào","start":0.4,"end":0.9}]' > "$out/words.json"
                printf '{"id":"%s","result":{"srtPath":"captions.srt","wordsPath":"words.json"}}\\n' "$id"
                """
            let entrypoint = directory.appendingPathComponent("provider.sh")
            try Data(script.utf8).write(to: entrypoint)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: entrypoint.path)
            let manifest = PluginManifest(
                id: "test.captions", name: LocalizedText(["en": "Test captions"]), version: "1.0.0", apiVersion: 1,
                entrypoint: "provider.sh", capabilities: ["captions.transcribe"],
                providers: [PluginProvider(id: "test.words", capability: "captions.transcribe", name: "Words")])
            try JSONEncoder().encode(manifest).write(to: directory.appendingPathComponent("plugin.json"))
        }
    }

    private func open(_ sandbox: Sandbox) async throws -> (ProjectSession, HeadlessSessionHost, String) {
        let host = HeadlessSessionHost(
            settings: SessionSettings(agentsCanEdit: true, agentActionsAutoApproved: false), plugins: sandbox.service)
        let registry = CommandRegistry(host: .headless)
        let session = try await ProjectSession.open(
            sandbox.file, host: host, engine: AVFoundationRenderEngine(), registry: registry)
        session.registerCommands(on: registry)
        // The clip the captions land over.
        try session.commit(.insert(track: "a1", item: Item(id: "c", media: "m", at: 0, duration: 30)), label: "Clip")
        return (session, host, registry.issueToken(author: .claude))
    }

    @Test("captions.generate fails with capability_missing when no plugin provides captions.transcribe")
    func missingProvider() async throws {
        let sandbox = try Sandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }
        let (session, host, token) = try await open(sandbox)
        defer { session.releaseLock(); withExtendedLifetime(host) {} }
        let response = await session.registry.handle(
            RPCRequest(method: "captions.generate", params: ["media": .string("m")], token: token))
        #expect(response.error?.category == .capabilityMissing, "\(String(describing: response.error))")
        #expect(session.jobs.jobs.isEmpty)
    }

    @Test("captions.generate runs as a job with a provider plugin, keeps the source transcript and adds the captions")
    func providerJob() async throws {
        let sandbox = try Sandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }
        try sandbox.addCaptionsProvider()
        let (session, host, token) = try await open(sandbox)
        defer { session.releaseLock(); withExtendedLifetime(host) {} }
        func call(_ method: String, _ params: [String: JSONValue]) async -> RPCResponse {
            await session.registry.handle(RPCRequest(method: method, params: params, token: token))
        }
        let dry = await call("captions.generate", ["media": .string("m"), "dryRun": .bool(true)])
        #expect(dry.result?.object["dryRun"] == .bool(true), "\(String(describing: dry.error))")
        #expect(session.jobs.jobs.isEmpty)

        let started = await call("captions.generate", ["media": .string("m"), "requestId": .string("r1")])
        let job = try #require(started.result?.object["job"]?.string, "\(String(describing: started.error))")
        let again = await call("captions.generate", ["media": .string("m"), "requestId": .string("r1")])
        #expect(again.result?.object["job"] == .string(job))
        #expect(again.result?.object["reused"] == .bool(true))

        let waited = await call("jobs.wait", ["job": .string(job), "done": .bool(true), "timeout": .integer(30)])
        let finished = try #require(waited.result?.object["job"]?.object, "\(String(describing: waited.error))")
        #expect(finished["state"] == .string("completed"), "\(finished)")
        #expect(finished["result"]?.object["transcript"] == .string("transcribed"))
        let captions = session.project.tracks.filter { $0.role == TrackRole.captions }.flatMap(\.items)
        #expect(captions.count == 1)
        #expect(try await session.storedTranscript("m")?.words.map(\.text) == ["Xin", "chào"])
        #expect(host.calling.isEmpty)
    }
}
