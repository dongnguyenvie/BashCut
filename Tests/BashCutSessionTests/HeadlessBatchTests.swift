import BashCutAutomation
import BashCutPlugin
import BashCutPlugins
import BashCutProject
import BashCutServices
import BashCutStorage
import BashCutTestSupport
import Foundation
import os
import Testing

@testable import BashCutSession

/// Headless batches (#758, spec 15 §6): approval from a flag, policy or auto-approve; one project session per item;
/// a project open in the app fails its item with `file_conflict`; runs kept apart from the app's batch window. Media
/// is generated, the captions provider is a shell script and every folder is temporary.
@MainActor struct HeadlessBatchTests {
    private struct Sandbox {
        let root: URL
        var projects: URL { root.appendingPathComponent("projects", isDirectory: true) }
        var footage: URL { root.appendingPathComponent("footage", isDirectory: true) }
        var support: URL { root.appendingPathComponent("support", isDirectory: true) }
        var runs: HeadlessBatchRuns { .user(applicationSupport: support) }

        init() throws {
            root = try TestFixtures.temporaryDirectory("headless-batch")
            try FileManager.default.createDirectory(at: footage, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        }

        /// Two generated clips.
        func clips() async throws -> [URL] {
            let video = try await TestFixtures.requireVideo()
            return try (1...2).map { number in
                let url = footage.appendingPathComponent("clip-\(number).mp4")
                try FileManager.default.copyItem(at: video, to: url)
                return url
            }
        }

        /// A `captions.transcribe` provider in the user plugin folder that answers one caption.
        var service: CapabilityService {
            CapabilityService(
                roots: PluginRoots(user: root.appendingPathComponent("plugins"), bundled: nil),
                transport: PluginProcessRunner(timeout: 10), healthTransport: PluginProcessRunner(timeout: 5))
        }

        func addCaptionsProvider() throws {
            let directory = root.appendingPathComponent("plugins/test.captions", isDirectory: true)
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

        @MainActor func batch(
            allowed: Set<String> = [], autoApproves: Bool = false, audit: @escaping @Sendable (AuditEvent) -> Void = { _ in }
        ) -> HeadlessBatch {
            HeadlessBatch(
                options: HeadlessBatch.Options(
                    settings: SessionSettings(agentsCanEdit: true, agentActionsAutoApproved: autoApproves),
                    author: .claude, allowed: allowed, workingDirectory: root, defaultProjectsFolder: projects),
                runs: runs, presets: .user(applicationSupport: support), plugins: service, audit: audit,
                pollInterval: .milliseconds(50))
        }
    }

    private func pipeline(_ inputs: [JSONValue], projects: URL) -> JSONValue {
        .object([
            "name": .string("Headless draft"),
            "inputs": .array(inputs),
            "template": .object(["canvas": .string("landscape"), "outputs": .array([.string("quick-draft")])]),
            "steps": .array([
                .object(["action": .string("media.import"),
                         "params": .object(["path": .string("{input}"), "place": .bool(true)])]),
                .object(["action": .string("captions.generate"), "params": .object(["media": .string("{media}")])]),
                .object(["action": .string("review.run")]),
                .object(["action": .string(BatchRunner.exportAction)]),
            ]),
            "projectsFolder": .string(projects.path),
        ])
    }

    @Test("batch.run without a flag, policy or auto-approve is refused and audited; nothing runs or is kept")
    func refusedWithoutApproval() async throws {
        let sandbox = try Sandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }
        let clips = try await sandbox.clips()
        let audit = OSAllocatedUnfairLock<[AuditEvent]>(initialState: [])
        let batch = sandbox.batch { event in audit.withLock { $0.append(event) } }
        do {
            _ = try await batch.handle(
                "batch.run", ["pipeline": pipeline([.string(clips[0].path)], projects: sandbox.projects)])
            Issue.record("batch.run must need approval headless")
        } catch {
            #expect(RPCFailure.from(error).category == .permission, "\(error)")
        }
        #expect(audit.withLock { $0.contains { $0.method == "batch.run.denied" } })
        #expect(sandbox.runs.runs().isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: sandbox.projects.path).isEmpty)
    }

    @Test("An allowed batch runs captions, review and export; an item open in the app fails, then retry finishes it")
    func runsWithoutTheApp() async throws {
        let sandbox = try Sandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }
        try sandbox.addCaptionsProvider()
        let clips = try await sandbox.clips()
        // A project the app has open: its lock is held by an app holder.
        let existing = try await HeadlessBatchHost.createProject(
            ["name": .string("Open in app"), "directory": .string(sandbox.root.path)], defaultProjectsFolder: sandbox.projects)
        let existingFile = URL(fileURLWithPath: try #require(existing.object["project"]?.string))
        let appLock = try ProjectStorage.lock(existingFile, holder: ProjectLockHolder(host: .app))
        defer { appLock.release() }

        let audit = OSAllocatedUnfairLock<[AuditEvent]>(initialState: [])
        let batch = sandbox.batch(allowed: ["batch.run", "batch.retry"]) { event in audit.withLock { $0.append(event) } }
        let inputs: [JSONValue] = [
            .object(["path": .string(existingFile.deletingLastPathComponent().path), "kind": .string("project")]),
            .string(clips[0].path), .string(clips[1].path),
        ]
        let result = try await batch.handle("batch.run", ["pipeline": pipeline(inputs, projects: sandbox.projects)])
        let fields = result.object
        #expect(fields["approved"] == .bool(true))
        #expect(fields["policy"] == .string("flag"))
        #expect(audit.withLock { $0.contains { $0.method == "batch.run.auto-approved" && $0.policy == "flag" } })
        let id = try #require(fields["batch"]?.string)
        let run = try #require(sandbox.runs.run(id))
        #expect(run.state == .completed)
        #expect(run.items.map(\.state) == [.failed, .completed, .completed], "\(run.items.map(\.error))")
        #expect(run.items[0].errorCategory == "file_conflict", "\(String(describing: run.items[0].error))")
        for item in run.items.dropFirst() {
            #expect(item.steps.map(\.state) == [.completed, .completed, .completed, .completed], "\(item.steps)")
            let file = try #require(item.project)
            let saved = try Project.decode(Data(contentsOf: file))
            #expect(saved.outputPresets == ["quick-draft"])
            let captions = saved.tracks.first { $0.role == TrackRole.captions }?.items ?? []
            #expect(captions.count == 1)
            let output = try #require(item.outputs.first)
            #expect(output.hasPrefix(file.deletingLastPathComponent().appendingPathComponent("render").path))
            #expect(FileManager.default.fileExists(atPath: output))
            // The item's session closed and let go of its project.
            #expect(ProjectLocks.probe(file) == .free)
        }
        // Kept only in the headless store, never in the app's Runs.json.
        #expect(!FileManager.default.fileExists(atPath: BatchRunStore.user(applicationSupport: sandbox.support).file.path))
        #expect(!sandbox.runs.isLive(id))

        let status = try await batch.handle("batch.status", ["batch": .string(id)])
        #expect(status.object["state"] == .string("completed"))
        let cancel = try await batch.handle("batch.cancel", ["batch": .string(id)])
        #expect(cancel.object["cancelled"] == .bool(false))

        appLock.release()
        let retried = try await batch.handle("batch.retry", ["batch": .string(id)])
        #expect(retried.object["policy"] == .string("flag"))
        let again = try #require(sandbox.runs.run(id))
        // Its session opens now; the pipeline's import of a project input is what fails.
        #expect(again.items[0].steps.first?.state == .failed, "\(again.items[0].steps)")
        #expect(again.items[0].errorCategory == nil)
    }

    @Test("A headless pipeline refuses steps that need the app and a brand kit; presets save with that check")
    func headlessCheck() throws {
        let appOnly = try BatchPipeline(json: .object([
            "inputs": .array([.string("/tmp/a.mp4")]),
            "steps": .array([.object(["action": .string("export.cover"), "params": .object(["frame": .integer(0)])])]),
        ]))
        #expect(throws: RPCFailure.self) { try HeadlessBatch.check(appOnly) }
        let branded = try BatchPipeline(json: .object([
            "inputs": .array([.string("/tmp/a.mp4")]), "template": .object(["brand": .string("kit")]),
            "steps": .array([.object(["action": .string("export")])]),
        ]))
        #expect(throws: RPCFailure.self) { try HeadlessBatch.check(branded) }
        let plain = try BatchPipeline(json: .object([
            "inputs": .array([.string("/tmp/a.mp4")]), "template": .object(["outputs": .array([.string("quick-draft")])]),
            "steps": .array([.object(["action": .string("captions.generate")]), .object(["action": .string("export")])]),
        ]))
        try HeadlessBatch.check(plain)
    }

    @Test("project create one-shot makes the folder without opening it and refuses brand and importFootage")
    func createOneShot() async throws {
        let sandbox = try Sandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }
        let created = try await HeadlessBatchHost.createProject(["name": .string("Solo")], defaultProjectsFolder: sandbox.projects)
        let file = URL(fileURLWithPath: try #require(created.object["project"]?.string))
        #expect(file.deletingLastPathComponent().deletingLastPathComponent() == sandbox.projects)
        #expect(FileManager.default.fileExists(atPath: file.path))
        #expect(ProjectLocks.probe(file) == .free)
        for refused: [String: JSONValue] in [
            ["name": .string("A"), "brand": .string("kit")],
            ["name": .string("B"), "importFootage": .bool(true), "footage": .string(sandbox.footage.path)],
        ] {
            await #expect(throws: RPCFailure.self) {
                _ = try await HeadlessBatchHost.createProject(refused, defaultProjectsFolder: sandbox.projects)
            }
        }
    }
}
