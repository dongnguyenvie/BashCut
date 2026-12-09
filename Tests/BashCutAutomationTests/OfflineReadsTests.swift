import BashCutProject
import BashCutTestSupport
import Foundation
import Testing

@testable import BashCutAutomation

/// `bashcut --offline` (#755) on a generated saved project: each read matches what the app's handler returns for the
/// same project, because both call the `ProjectReads` functions.
struct OfflineReadsTests {
    /// A saved project folder: one audio media with a stored transcript, a clip that plays it, a caption, two edits
    /// in the undo journal.
    private struct Saved {
        let root: URL
        let file: URL
        let history: ProjectHistory
        var project: Project { history.project }
    }

    private func saved() throws -> Saved {
        let root = try TestFixtures.temporaryDirectory("offline-reads")
        let audio = root.appendingPathComponent("voice.wav")
        try Data(repeating: 3, count: 4096).write(to: audio)
        var project = Project(name: "Offline", fps: FrameRate(30, 1))
        project.media = [
            Media(fields: [
                "id": .string("m"), "kind": .string("audio"), "path": .string("voice.wav"),
                "fps": .array([.integer(30), .integer(1)]), "frames": .integer(300),
            ])
        ]
        var history = ProjectHistory(project: project)
        let audioTrack = try #require(project.tracks.first { $0.id == "a1" }?.id)
        try history.apply(
            .insert(track: audioTrack, item: Item(id: "clip", media: "m", at: 0, duration: 150)), label: "Place voice",
            author: .user)
        let textTrack = try #require(history.project.tracks.first { $0.kind == "text" }?.id)
        var caption = Item(id: "cap", at: 0, duration: 60)
        caption["text"] = .string("hello there")
        try history.apply(.insert(track: textTrack, item: caption), label: "Caption", author: .claude)

        let file = root.appendingPathComponent(ProjectFiles.projectFileName)
        try history.project.data().write(to: file)
        try FileManager.default.createDirectory(
            at: ProjectFiles.dataFolder(for: file), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(history).write(to: ProjectFiles.historyJournal(for: file))

        let key = try SourceTranscript.cacheKey(for: audio)
        let transcript = SourceTranscript(
            key: key, language: "en", provider: [:], transcribedAt: "t",
            phrases: [.init(start: 0, end: 2, text: "we went to the market")],
            words: ["we", "went", "to", "the", "market"].enumerated().map { index, word in
                .init(text: word, start: Double(index) * 0.4, end: Double(index) * 0.4 + 0.3)
            })
        try ProjectCache.store(transcript, .transcripts, key: key, projectRoot: root)
        return Saved(root: root, file: file, history: history)
    }

    private func offline(_ method: String, _ params: [String: JSONValue] = [:], _ saved: Saved) throws -> JSONValue {
        try OfflineReads.run(method, params: params, file: saved.file, workspace: nil)
    }

    /// The offline result without its `source`, after checking that object results carry it.
    private func stripped(_ value: JSONValue) -> JSONValue {
        guard case .object(var fields) = value else { return value }
        #expect(fields.removeValue(forKey: "source") == .string("saved-file"))
        return .object(fields)
    }

    @Test("The project is --project, else BASHCUT_PROJECT, else project.bashcut.json in the working directory")
    func projectResolution() throws {
        let saved = try saved()
        defer { try? FileManager.default.removeItem(at: saved.root) }
        let elsewhere = try TestFixtures.temporaryDirectory("offline-empty")
        defer { try? FileManager.default.removeItem(at: elsewhere) }
        let file = saved.file.standardizedFileURL.path
        #expect(try OfflineReads.projectFile(option: saved.root.path, environment: [:], directory: elsewhere).path == file)
        #expect(try OfflineReads.projectFile(option: nil, environment: ["BASHCUT_PROJECT": file], directory: elsewhere)
            .path == file)
        #expect(try OfflineReads.projectFile(option: nil, environment: ["BASHCUT_PROJECT": ""], directory: saved.root)
            .path == file)
        #expect(try OfflineReads.projectFile(option: "project.bashcut.json", environment: [:], directory: saved.root)
            .path == file)
        let failure = try #require(throws: RPCFailure.self) {
            try OfflineReads.projectFile(option: nil, environment: [:], directory: elsewhere)
        }
        #expect(failure.category == .invalidArguments)
    }

    @Test("Offline reads equal the app's results for the same saved project and carry source saved-file")
    func sameAsApp() throws {
        let saved = try saved()
        defer { try? FileManager.default.removeItem(at: saved.root) }
        let project = saved.project
        // What the app's handlers compute from the open document: the same functions on its project and history.
        let transcripts = ProjectReads.storedTranscripts(project, root: saved.root, workspace: nil)
        #expect(transcripts.keys.sorted() == ["m"])

        #expect(stripped(try offline("project.get", [:], saved)) == ProjectReads.project(project))
        #expect(stripped(try offline("timeline.get", [:], saved)) == ProjectReads.timeline(project, CommandArguments([:])))
        let text = try offline("timeline.get", ["format": .string("text")], saved)
        #expect(text == ProjectReads.timeline(project, CommandArguments(["format": .string("text")])))
        #expect(text.string?.contains("clip") == true)
        #expect(stripped(try offline("schema.get", [:], saved)) == ProjectReads.schema)

        let changes = stripped(try offline("timeline.changes", ["limit": .integer(10)], saved))
        #expect(changes == (try ProjectReads.changes(saved.history, CommandArguments(["limit": .integer(10)]))))
        #expect(changes.object["edits"]?.array.map { $0.object["label"] } == [.string("Caption"), .string("Place voice")])
        let agents = stripped(try offline("timeline.changes", ["limit": .integer(10), "author": .string("agent")], saved))
        #expect(agents.object["edits"]?.array.count == 1)

        let media = try offline("media.list", [:], saved)
        #expect(media == ProjectReads.mediaList(project) { _ in "none" })
        #expect(media.array.first?.object["proxy"] == .string("none"))

        let words = ["heard": JSONValue.bool(true)]
        let heard = stripped(try offline("transcript.words", words, saved))
        #expect(heard == ProjectReads.transcriptWords(project, CommandArguments(words), transcripts: transcripts))
        #expect(heard.object["words"]?.array.map { $0.object["text"] } == ["we", "went", "to", "the", "market"].map {
            .string($0)
        })
        #expect(heard.object["transcribed"] == .array([.string("m")]))
        let captions = stripped(try offline("transcript.words", [:], saved))
        #expect(captions == ProjectReads.transcriptWords(project, CommandArguments([:]), transcripts: [:]))

        let found = stripped(try offline("captions.find", ["text": .string("the market")], saved))
        #expect(found == ProjectReads.findSpoken("the market", in: project, transcripts: transcripts))
        #expect(found.object["wordSource"] == .string("transcript"))
        #expect(found.object["matches"]?.array.count == 1)
    }

    @Test("A proxy on disk shows as ready; an unsaved journal falls back to a fresh history")
    func proxyAndJournal() throws {
        let saved = try saved()
        defer { try? FileManager.default.removeItem(at: saved.root) }
        let proxies = ProjectCache.url(.proxies, projectRoot: saved.root)
        try FileManager.default.createDirectory(at: proxies, withIntermediateDirectories: true)
        try Data().write(to: proxies.appendingPathComponent("m.mov"))
        #expect(try offline("media.list", [:], saved).array.first?.object["proxy"] == .string("ready"))

        try Data("not json".utf8).write(to: ProjectFiles.historyJournal(for: saved.file))
        let changes = stripped(try offline("timeline.changes", ["limit": .integer(10)], saved))
        #expect(changes.object["edits"]?.array.isEmpty == true)
    }

    @Test("Session commands route to bashcut-headless, app-only commands to the app")
    func routes() {
        #expect(OfflineReads.route("timeline.get", params: [:]) == .local)
        #expect(OfflineReads.route("context.get", params: [:]) == .headless)
        #expect(OfflineReads.route("media.list", params: ["analysis": .bool(true)]) == .headless)
        #expect(OfflineReads.route("timeline.apply", params: [:]) == .headless)
        #expect(OfflineReads.route("agent.open", params: [:]) == .app)
        #expect(OfflineReads.route("batch.run", params: [:]) == .projectless)
        #expect(OfflineReads.route("project.create", params: [:]) == .projectless)
    }

    @Test("Other commands and media.list --analysis are not saved-file reads")
    func unsupported() throws {
        let saved = try saved()
        defer { try? FileManager.default.removeItem(at: saved.root) }
        for (method, params) in [
            ("context.get", [:]), ("timeline.apply", [:]), ("media.list", ["analysis": JSONValue.bool(true)]),
        ] {
            let failure = try #require(throws: RPCFailure.self) { try offline(method, params, saved) }
            #expect(failure.category == .unavailable)
            #expect(failure.message.contains("is not a saved-file read"))
        }
        let missing = saved.root.appendingPathComponent("gone.bashcut.json")
        let failure = try #require(throws: RPCFailure.self) {
            try OfflineReads.run("project.get", params: [:], file: missing, workspace: nil)
        }
        #expect(failure.category == .invalidArguments)
    }

    @Test("A project open in the app reads with openIn app")
    func openInApp() throws {
        let saved = try saved()
        defer { try? FileManager.default.removeItem(at: saved.root) }
        #expect(try offline("project.get", [:], saved).object["openIn"] == nil)
        let lock = try ProjectLocks.acquire(saved.file, holder: ProjectLockHolder(host: .app))
        #expect(try offline("project.get", [:], saved).object["openIn"] == .string("app"))
        lock.release()
        let headless = try ProjectLocks.acquire(saved.file, holder: ProjectLockHolder(host: .headless))
        defer { headless.release() }
        #expect(try offline("project.get", [:], saved).object["openIn"] == nil)
    }

    @Test("Every offline method is a read command in the catalog")
    func catalog() {
        for method in ProjectReads.offlineMethods {
            #expect(CommandCatalog.specs.first { $0.name == method }?.mode == .read, "\(method)")
        }
    }
}
