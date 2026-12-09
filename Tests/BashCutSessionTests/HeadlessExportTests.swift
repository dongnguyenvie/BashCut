import BashCutAutomation
import BashCutEngine
import BashCutProject
import BashCutServices
import BashCutStorage
import BashCutTestSupport
import Foundation
import os
import Testing

@testable import BashCutSession

/// Spec 15 §5: privileged exports headless, allowed by a flag, the project's policy file or the app's auto-approve.
@MainActor struct HeadlessExportTests {
    private func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("bashcut-export-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func request(_ outputs: [URL], overwrites: Bool = false) -> ApprovalRequest {
        ApprovalRequest(method: "export.start", author: .claude, arguments: [:], outputs: outputs, overwrites: overwrites)
    }

    @Test("The policy allows by flag, then the project's file, then the app's setting; refuses otherwise")
    func policyOrder() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let output = root.appendingPathComponent("render/out.mp4")
        let none = HeadlessPolicy(projectRoot: root)
        #expect(throws: (any Error).self) { try none.decide(request([output]), appAutoApproves: false) }
        #expect(try none.decide(request([output]), appAutoApproves: true) == "app-settings")
        #expect(try HeadlessPolicy(projectRoot: root, allowed: ["export.start"]).decide(request([output]), appAutoApproves: true) == "flag")
        try HeadlessPolicy.setAllowsExports(true, projectRoot: root)
        #expect(HeadlessPolicy.allowsExports(projectRoot: root))
        #expect(try none.decide(request([output]), appAutoApproves: false) == "project")
        try HeadlessPolicy.setAllowsExports(false, projectRoot: root)
        #expect(!FileManager.default.fileExists(atPath: HeadlessPolicy.fileURL(projectRoot: root).path))
        #expect(throws: (any Error).self) { try HeadlessPolicy.parseAllow("export.start,app.update") }
        #expect(try HeadlessPolicy.parseAllow(" export.otio , export.start") == ["export.start", "export.otio"])
    }

    @Test("Outputs stay in the project folder or the policy's outputs; replacing files needs the overwrite permission")
    func policyRules() throws {
        let root = try folder()
        let elsewhere = try folder()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: elsewhere)
        }
        let flag = HeadlessPolicy(projectRoot: root, allowed: ["export.start"])
        let outside = elsewhere.appendingPathComponent("out.mp4")
        do {
            _ = try flag.decide(request([outside]), appAutoApproves: true)
            Issue.record("an output outside the project must be refused")
        } catch { #expect(RPCFailure.from(error).category == .permission) }
        let sibling = root.deletingLastPathComponent().appendingPathComponent(root.lastPathComponent + "-x/out.mp4")
        #expect(throws: (any Error).self) { try flag.decide(request([sibling]), appAutoApproves: true) }
        let relative = "../" + elsewhere.lastPathComponent + "/"
        try HeadlessPolicy.write(HeadlessPolicy.File(allow: [], outputs: [relative]), projectRoot: root)
        #expect(try flag.decide(request([outside]), appAutoApproves: false) == "flag")
        let inside = root.appendingPathComponent("render/out.mp4")
        #expect(throws: (any Error).self) { try flag.decide(request([inside], overwrites: true), appAutoApproves: false) }
        let overwriting = HeadlessPolicy(projectRoot: root, allowed: ["export.start"], allowsOverwrite: true)
        #expect(try overwriting.decide(request([inside], overwrites: true), appAutoApproves: false) == "flag")
        try HeadlessPolicy.write(HeadlessPolicy.File(allow: [], outputs: [], overwrite: true), projectRoot: root)
        #expect(try flag.decide(request([inside], overwrites: true), appAutoApproves: false) == "flag")
        try Data("{".utf8).write(to: HeadlessPolicy.fileURL(projectRoot: root))
        #expect(throws: (any Error).self) { try flag.decide(request([inside]), appAutoApproves: false) }
    }

    @Test("export.start headless: refused and audited without a policy; with --allow it exports, and jobs.wait ends it")
    func exportStart() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        try await FileManager.default.copyItem(at: TestFixtures.requireVideo(), to: root.appendingPathComponent("clip.mp4"))
        let media = Media(fields: [
            "id": .string("m"), "path": .string("clip.mp4"), "fps": FrameRate().json, "frames": .integer(59),
        ])
        let project = try Project(name: "Export").applying(.group(label: "Fixture", author: .user, ops: [
            .addMedia(media), .insert(track: "v1", item: Item(id: "clip", media: "m", at: 0, duration: 30)),
        ])).project
        let file = root.appendingPathComponent(ProjectStorage.projectFileName)
        try project.data().write(to: file)
        let audit = OSAllocatedUnfairLock<[AuditEvent]>(initialState: [])
        let settings = SessionSettings(agentsCanEdit: true, agentActionsAutoApproved: false)

        for allowed in [Set<String>(), ["export.start"]] {
            let registry = CommandRegistry(host: .headless) { event in audit.withLock { $0.append(event) } }
            let host = HeadlessSessionHost(
                settings: settings, policy: HeadlessPolicy(projectRoot: root, allowed: allowed), registry: registry)
            let session = try await ProjectSession.open(file, host: host, engine: AVFoundationRenderEngine(), registry: registry)
            defer { session.releaseLock(); withExtendedLifetime(host) {} }
            session.registerCommands(on: registry)
            let token = registry.issueToken(author: .claude)
            let started = await registry.handle(RPCRequest(
                method: "export.start", params: ["preset": .string("quick-draft"), "name": .string("out")], token: token))
            guard !allowed.isEmpty else {
                #expect(started.error?.category == .permission)
                #expect(audit.withLock { $0.contains { $0.method == "export.start.denied" } })
                continue
            }
            let result = try #require(started.result?.object, "\(String(describing: started.error))")
            #expect(result["approval"] == .string("approved"))
            #expect(result["policy"] == .string("flag"))
            let job = try #require(result["job"]?.string)
            let waited = await registry.handle(RPCRequest(
                method: "jobs.wait", params: ["job": .string(job), "timeout": .integer(120), "done": .bool(true)], token: token))
            #expect(waited.result?.object["timedOut"] == .bool(false))
            #expect(session.jobs.job(job)?.state == .completed)
            #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("render/out.mp4").path))
            #expect(audit.withLock { $0.contains { $0.method == "export.start.auto-approved" && $0.policy == "flag" } })
            #expect(await registry.handle(RPCRequest(method: "export.status", token: token)).error == nil)
        }
    }
}
