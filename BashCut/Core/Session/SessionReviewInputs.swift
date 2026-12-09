import BashCutAgent
import BashCutAutomation
import BashCutProject
import BashCutStorage
import Foundation

/// What the review reads beyond the project, from the project folder and its cache: the run log, the media content
/// keys, stored subject boxes and beat grids, the words heard and the knowledge claims.
public extension ProjectSession {
    /// The run log of the saved project (spec 13 §5).
    var runLog: RunLog? { projectRoot.map { RunLog(projectRoot: $0) } }

    /// `run.checklist`: derived from the plan and the run log (empty before the first save).
    var runChecklist: JSONValue { WorkflowChecklist.json(project, entries: runLog?.entries() ?? []) }

    /// Logs a stage BashCut saw done for an agent (`auto: true`); never for the user's own work.
    func logAutoStage(_ stage: String, evidence: [String], author: Author) {
        guard author != .user, let log = runLog else { return }
        let entries = log.entries()
        // Once per revision for review and export (a pass or an export proves that revision); the building stages
        // once, while their latest entry is still BashCut's own done, so every plan apply does not log them again.
        let latest = entries.last { $0["kind"]?.string == "stage" && $0["stage"]?.string == stage }
        if let latest, latest["status"]?.string == "done",
            latest["rev"] == .integer(project.revision) || (latest["auto"] == .bool(true) && !["review", "export"].contains(stage))
        { return }
        if stage == "review", WorkflowChecklist.stagesGuard(project, entries: entries) != nil { return }
        if stage == "rough-cut", host?.sessionSettings.strategyGateSkipped == true,
            WorkflowChecklist.strategyGuard(project, entries: entries) != nil
        { return }
        let entry: [String: JSONValue] = [
            "kind": .string("stage"), "stage": .string(stage), "status": .string("done"),
            "evidence": .array(evidence.map(JSONValue.string)), "author": .string(author.rawValue),
            "rev": .integer(project.revision), "auto": .bool(true),
        ]
        do { try log.append(entry) } catch { DebugLog.write(.automation, "auto stage not logged: \(error)") }
    }

    /// The content key of a media file, which review checks results are stored against (P2-G6).
    func sourceKey(_ mediaID: String) -> String? {
        guard let (_, url) = mediaFile(mediaID) else { return nil }
        do { return try ProjectCache.contentKey(for: url, namespace: SourceHash.mediaNamespace) } catch {
            DebugLog.write(.review, "no content key for \(mediaID): \(error.localizedDescription)")
            return nil
        }
    }

    /// The project folder and the file of `mediaID`, when both are there (`analysisSource` without the reason).
    func mediaFile(_ mediaID: String) -> (root: URL, url: URL)? {
        guard let root = projectRoot, let media = project.media.first(where: { $0.id == mediaID }),
            let url = Self.sourceURL(media, root: root, workspace: workspace)
        else { return nil }
        return (root, url)
    }

    /// Current content keys of the media review checks results against (P2-G6).
    func sourceMediaKeys() -> [String: String] {
        Dictionary(uniqueKeysWithValues: project.sourceKeyedMedia.compactMap { id in sourceKey(id).map { (id, $0) } })
    }

    nonisolated static func subjectsKey(_ url: URL) throws -> String {
        try ProjectCache.contentKey(for: url, namespace: "media-subjects-v1")
    }

    /// The stored `media.subjects` boxes of a media file, when its content still matches.
    func storedSubjects(_ mediaID: String) -> MediaSubjects? {
        guard let source = mediaFile(mediaID) else { return nil }
        let key: String
        do { key = try Self.subjectsKey(source.url) } catch {
            DebugLog.write(.review, "no subjects key for \(mediaID): \(error.localizedDescription)")
            return nil
        }
        guard let record = ProjectCache.record(JSONValue.self, .subjects, key: key, projectRoot: source.root),
            record.object["key"]?.string == key
        else { return nil }
        return MediaSubjects(json: record)
    }

    /// Stored boxes of every picture media on a visible video layer, for `review.layout`.
    func reviewSubjects() -> [String: MediaSubjects] {
        let used = Set(project.tracks.filter { $0.kind == TrackKind.video && !$0.isHidden }.flatMap(\.items)
            .compactMap(\.mediaID))
        var result: [String: MediaSubjects] = [:]
        for id in used { result[id] = storedSubjects(id) }
        return result
    }

    nonisolated static func beatKey(_ url: URL) throws -> String {
        try ProjectCache.contentKey(for: url, namespace: "media-beats-v1")
    }

    /// The stored beat grid of a media file, when its content still matches.
    func storedBeatGrid(_ mediaID: String) throws -> JSONValue? {
        let source = try analysisSource(mediaID)
        let key = try Self.beatKey(source.url)
        guard let record = ProjectCache.record(JSONValue.self, .beats, key: key, projectRoot: source.root),
            record.object["key"]?.string == key
        else { return nil }
        return record
    }

    /// The stored beat grid, nil (logged) when the file or its record cannot be read.
    private func storedBeatGridIfAny(_ mediaID: String) -> JSONValue? {
        do { return try storedBeatGrid(mediaID) } catch {
            DebugLog.write(.review, "no beat grid for \(mediaID): \(error.localizedDescription)")
            return nil
        }
    }

    /// Timeline frames where `seconds` of `media` play, through every clip of it.
    func timelineFrames(of seconds: [Double], media: Media) -> [JSONValue] {
        var frames: [JSONValue] = []
        for item in project.tracks.flatMap(\.items) where item.mediaID == media.id {
            let start = Double(item.sourceIn) / media.fps.value
            let end = start + item.sourceSeconds(afterFrames: item.duration, fps: project.fps)
            for second in seconds where second >= start && second <= end {
                let frame = item.at + Int(item.timelineFrames(atSourceSeconds: second - start, fps: project.fps).rounded())
                frames.append(.object(["seconds": .number(second), "item": .string(item.id), "frame": .integer(frame)]))
            }
        }
        return frames
    }

    /// The strength (0–1) of each timeline beat whose music has a stored grid with strengths, by timeline frame; empty
    /// without one.
    func timelineBeatStrengths() -> [Int: Double] {
        guard let mediaID = project.beatGridMediaID,
            let media = project.media.first(where: { $0.id == mediaID }),
            let record = storedBeatGridIfAny(mediaID)?.object,
            let strengths = record["grid"]?.object["strengths"]?.array.compactMap(\.double),
            let seconds = record["beatsSeconds"]?.array.compactMap(\.double), strengths.count == seconds.count
        else { return [:] }
        let bySecond = Dictionary(zip(seconds, strengths), uniquingKeysWith: { first, _ in first })
        var result: [Int: Double] = [:]
        for row in timelineFrames(of: seconds, media: media) {
            guard let frame = row.object["frame"]?.int, let second = row.object["seconds"]?.double,
                let strength = bySecond[second]
            else { continue }
            result[frame] = max(result[frame] ?? 0, strength)
        }
        return result
    }

    /// The words heard through the clips from stored transcripts, else the caption words.
    func syncWords() async -> (words: [ReviewSync.WordSpan], source: String) {
        ProjectReads.syncWords(project, transcripts: await heardTranscripts(media: nil))
    }

    /// The knowledge claims the review checks text against: the project's and the user's (#100), with the memos
    /// older builds left in the workspace or the home folder.
    func knowledgeClaims() -> [String] {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let store = AgentKnowledgeStore(
            project: projectRoot, user: AgentKnowledgeStore.userFolder(applicationSupport: support),
            legacyFolders: [workspace, FileManager.default.homeDirectoryForCurrentUser].compactMap { $0 })
        do { return try store.claims().map(\.text) } catch {
            DebugLog.write(.review, "knowledge claims not read: \(error.localizedDescription)")
            return []
        }
    }
}
