import BashCutAutomation
import BashCutEngine
import BashCutProject
import BashCutServices
import BashCutStorage
import BashCutTestSupport
import Foundation
import Testing

@testable import BashCutSession

@MainActor struct ProjectSessionTests {
    private func projectFile() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("bashcut-session-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(ProjectStorage.projectFileName)
        try Project(name: "Session").data().write(to: file)
        return file
    }

    private func open(
        _ file: URL, settings: SessionSettings = SessionSettings(agentsCanEdit: true, agentActionsAutoApproved: false)
    ) async throws -> (ProjectSession, HeadlessSessionHost) {
        let host = HeadlessSessionHost(settings: settings)
        let registry = CommandRegistry(host: .headless)
        let session = try await ProjectSession.open(file, host: host, engine: AVFoundationRenderEngine(), registry: registry)
        return (session, host)
    }

    @Test("A headless registry handles exactly the commands both hosts run, and refuses app-only ones as host_unsupported")
    func headlessRegistry() async throws {
        let file = try projectFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let (session, _) = try await open(file)
        defer { session.releaseLock() }
        session.registerCommands(on: session.registry)
        let any = CommandCatalog.specs.filter { $0.hosts == .any }.map(\.name).sorted()
        #expect(session.registry.handledCommands == any)
        #expect(Set(any) == CommandCatalog.sessionCommands)
        #expect(session.registry.unhandledCommands.isEmpty)
        let appOnly = try #require(CommandCatalog.specs.first { $0.hosts == .app })
        let response = await session.registry.handle(RPCRequest(method: appOnly.name))
        #expect(response.error?.code == -32000)
        #expect(response.error?.category == .hostUnsupported)
        #expect(response.error?.data?.object["retryable"] == .bool(false))
    }

    @Test("Moved read handlers answer through the headless registry: context.get reports the headless host")
    func headlessReads() async throws {
        let file = try projectFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let (session, host) = try await open(file)
        defer { session.releaseLock(); withExtendedLifetime(host) {} }
        session.registerCommands(on: session.registry)
        let token = session.registry.issueToken(author: .claude)
        let context = await session.registry.handle(RPCRequest(method: "context.get", token: token))
        let fields = try #require(context.result?.object)
        #expect(fields["host"] == .string("headless"))
        #expect(fields["rev"] == .integer(0))
        #expect(fields["dirty"] == .bool(false))
        #expect(fields["playhead"] == .null)
        #expect(fields["selectedItems"] == .array([]))
        #expect(fields["agentPermissions"]?.object["edits"] == .bool(true))
        #expect(fields["agentPermissions"]?.object["autoApprove"] == .bool(false))
        let timeline = await session.registry.handle(
            RPCRequest(method: "timeline.get", params: ["format": .string("text")], token: token))
        #expect(timeline.result?.string?.contains("Session") == true)
        let media = await session.registry.handle(RPCRequest(method: "media.list", token: token))
        #expect(media.result == .array([]))
    }

    @Test("Project-data reads answer headless: project data and credits, selects, variants, inventory, digest, history")
    func headlessProjectReads() async throws {
        let file = try projectFile()
        let folder = file.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }
        var project = try Project.decode(Data(contentsOf: file))
        project["brief"] = .object(["goal": .string("Teaser")])
        try project.data().write(to: file)
        let (session, host) = try await open(file)
        defer { session.releaseLock(); withExtendedLifetime(host) {} }
        session.registerCommands(on: session.registry)
        let token = session.registry.issueToken(author: .claude)
        func call(_ method: String, _ params: [String: JSONValue] = [:]) async -> RPCResponse {
            await session.registry.handle(RPCRequest(method: method, params: params, token: token))
        }
        #expect(await call("project.data", ["key": .string("brief")]).result?.object["goal"] == .string("Teaser"))
        #expect(await call("project.credits").error == nil)
        #expect(await call("selects.list").result?.object["selects"] == .array([]))
        #expect(await call("variants.list", ["directory": .string(folder.path)]).result?.object["variants"] == .array([]))
        let inventory = await call("media.inventory").result?.object
        #expect(inventory?["totals"]?.object["media"] == .integer(0))
        let digest = await call("media.digest", ["as": .string("json")]).result?.object
        #expect(digest?["media"] == .array([]))
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("analysis/digest.json").path))
        #expect(await call("export.history").result?.object["count"] == .integer(0))
    }

    @Test("Review reads run headless on generated media: run, measure, picture, shots, sync, coverage, packet")
    func headlessReview() async throws {
        let file = try projectFile()
        let folder = file.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }
        try await FileManager.default.copyItem(at: TestFixtures.requireVideo(), to: folder.appendingPathComponent("clip.mp4"))
        let media = Media(fields: [
            "id": .string("m"), "path": .string("clip.mp4"), "fps": FrameRate().json, "frames": .integer(59),
        ])
        let project = try Project(name: "Session").applying(.group(label: "Fixture", author: .user, ops: [
            .addMedia(media), .insert(track: "v1", item: Item(id: "clip", media: "m", at: 0, duration: 30)),
        ])).project
        try project.data().write(to: file)
        let (session, host) = try await open(file)
        defer { session.releaseLock(); withExtendedLifetime(host) {} }
        session.registerCommands(on: session.registry)
        let token = session.registry.issueToken(author: .claude)
        func call(_ method: String, _ params: [String: JSONValue] = [:]) async -> RPCResponse {
            await session.registry.handle(RPCRequest(method: method, params: params, token: token))
        }
        let review = await call("review.run", ["summary": .bool(true)])
        #expect(review.error == nil)
        #expect(review.result?.object["rev"] == .integer(session.project.revision))
        #expect(review.result?.object["round"] == .integer(1))
        #expect(await call("review.picture").error?.code == -32602)
        let job = try #require(await call("review.measure", ["plugins": .bool(false)]).result?.object["job"]?.string)
        let waited = try await session.waitForJobs([job], seconds: 60).object
        #expect(waited["timedOut"] == .bool(false))
        #expect(session.jobs.job(job)?.state == .completed)
        let picture = await call("review.picture", ["samples": .bool(false)])
        #expect(picture.error == nil)
        #expect(await call("review.shots", ["summary": .bool(true)]).error == nil)
        #expect(await call("review.sync").result?.object["wordSource"] != nil)
        #expect(await call("review.coverage").error == nil)
        #expect(await call("script.check", ["text": .string("Hello")]).result?.object["wordSource"] != nil)
        let packet = await call("review.packet").result?.object
        let path = try #require(packet?["path"]?.string)
        #expect(FileManager.default.fileExists(atPath: URL(fileURLWithPath: path).appendingPathComponent("issues.json").path))
        #expect(await call("review.verify", ["id": .string("missing")]).error != nil)
    }

    @Test("A second host on a locked project fails with file_conflict; closing the first frees it")
    func secondHostConflicts() async throws {
        let file = try projectFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let (first, _) = try await open(file)
        #expect(first.lock?.isHeld == true)
        #expect(first.project.name == "Session")
        do {
            _ = try await open(file)
            Issue.record("A second session must not open a locked project")
        } catch {
            let failure = RPCFailure.from(error)
            #expect(failure.code == -32003)
            #expect(failure.category == .fileConflict)
            #expect(failure.data?.object["holder"]?.object["host"] == .string("headless"))
        }
        first.releaseLock()
        let (second, _) = try await open(file)
        second.releaseLock()
    }

    @Test("Edits answer headless with baseRev: dry run and fingerprint, apply, a stale base, edit commands, undo and redo")
    func headlessEdits() async throws {
        let file = try projectFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let (session, host) = try await open(file)
        defer { session.releaseLock(); withExtendedLifetime(host) {} }
        session.registerCommands(on: session.registry)
        let token = session.registry.issueToken(author: .claude)
        func call(_ method: String, _ params: [String: JSONValue] = [:]) async -> RPCResponse {
            await session.registry.handle(RPCRequest(method: method, params: params, token: token))
        }
        let media = Media(fields: [
            "id": .string("m"), "path": .string("clip.mp4"), "fps": FrameRate().json, "frames": .integer(60),
        ])
        let clip = Item(id: "t1", media: "m", at: 0, duration: 30)
        let insert: JSONValue = .array([
            .object(["op": .string("addMedia"), "media": .object(media.fields)]),
            .object(["op": .string("insert"), "track": .string("v1"), "item": .object(clip.fields)]),
        ])
        let base: JSONValue = .integer(session.project.revision)
        let dry = await call("timeline.apply", ["label": .string("Title"), "ops": insert, "baseRev": base, "dryRun": .bool(true)])
        let fingerprint = try #require(dry.result?.object["fingerprint"]?.string, "\(String(describing: dry.error))")
        #expect(dry.result?.object["outsideScope"] == nil)
        #expect(session.project.revision == 0)
        let applied = await call("timeline.apply", [
            "label": .string("Title"), "ops": insert, "baseRev": base, "expectFingerprint": .string(fingerprint),
        ])
        let revision = try #require(applied.result?.object["rev"]?.int, "\(String(describing: applied.error))")
        #expect(revision == 1)
        #expect(session.project.tracks.flatMap(\.items).contains { $0.id == "t1" })
        #expect(session.dirty)
        let layers = session.project.tracks.count

        let stale = await call("layers.add", ["kind": .string("video"), "baseRev": base])
        #expect(stale.error?.category == .staleRevision)
        let layer = await call("layers.add", ["kind": .string("video"), "baseRev": .integer(revision)])
        #expect(layer.result?.object["rev"] == .integer(2), "\(String(describing: layer.error))")
        // Headless has no selection: a command that falls back to it needs its item named.
        #expect(await call("clip.volume", ["db": .number(-6), "baseRev": .integer(2)]).error?.category == .invalidArguments)
        #expect(await call("timeline.undo", ["baseRev": .integer(2)]).result?.object["rev"] == .integer(3))
        #expect(session.project.tracks.count == layers)
        let redo = await call("timeline.redo", ["baseRev": .integer(3)])
        #expect(redo.result?.object["rev"] == .integer(4), "\(String(describing: redo.error))")
        let changes = await call("timeline.changes", ["limit": .integer(10)])
        #expect(changes.result?.object["edits"]?.array.isEmpty == false)
    }

    @Test("Agent edits follow the app's setting: on, they commit and save; off, they fail with permission")
    func agentEditSetting() async throws {
        let file = try projectFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let (session, host) = try await open(file)
        let result = try session.commitEdit(.setFormat(width: 1280, height: 720), label: "Landscape", author: .claude)
        #expect(result.changed)
        #expect(session.dirty)
        try await session.save()
        #expect(!session.dirty)
        #expect(try Project.decode(Data(contentsOf: file)).width == 1280)
        try session.commitUndo(author: .claude)
        #expect(session.project.width != 1280)
        session.releaseLock()
        withExtendedLifetime(host) {}

        let (locked, lockedHost) = try await open(file, settings: SessionSettings(agentsCanEdit: false, agentActionsAutoApproved: true))
        defer { locked.releaseLock(); withExtendedLifetime(lockedHost) {} }
        #expect(throws: RPCFailure.self) {
            try locked.commitEdit(.setFormat(width: 720, height: 720), label: "Square", author: .claude)
        }
        // The user's own edits are not agent edits.
        #expect(try locked.commitEdit(.setFormat(width: 720, height: 720), label: "Square", author: .user).changed)
    }

    @Test("Headless approval: the app's auto-approve setting runs the action with policy app-settings; off fails")
    func approval() throws {
        let request = ApprovalRequest(method: "export.start", author: .claude, arguments: [:])
        let approving = HeadlessSessionHost(settings: SessionSettings(agentsCanEdit: true, agentActionsAutoApproved: true))
        var ran = false
        let outcome = try approving.approve(request) { ran = true }
        #expect(ran && outcome.autoApproved && outcome.policy == "app-settings")
        let asking = HeadlessSessionHost(settings: SessionSettings(agentsCanEdit: true, agentActionsAutoApproved: false))
        do {
            _ = try asking.approve(request) { Issue.record("must not run") }
            Issue.record("approval must fail without auto-approve")
        } catch { #expect(RPCFailure.from(error).category == .permission) }
    }

    @Test("Flags only narrow the app's settings")
    func narrowing() {
        let settings = SessionSettings(agentsCanEdit: true, agentActionsAutoApproved: true)
        #expect(settings.narrowed(noEdits: true).agentsCanEdit == false)
        #expect(settings.narrowed(noAutoApprove: true).agentActionsAutoApproved == false)
        let off = SessionSettings(agentsCanEdit: false, agentActionsAutoApproved: false)
        #expect(off.narrowed() == off)
    }
}
