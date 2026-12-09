import AppKit
import BashCutAutomation
import BashCutEngine
import BashCutProject
import BashCutServices
import BashCutSession

extension ProjectDocument {
    /// Imports files onto `trackID`, or onto the main video track when nil.
    func importMedia(kind: String = "video", trackID: String? = nil) {
        guard let root = fileURL?.deletingLastPathComponent() else { return }
        guard let trackID = trackID ?? project.track(role: TrackRole.main, kind: "video")?.id else {
            message = String(localized: "Add a main video track first")
            return
        }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = kind == "audio" ? [.audio] : [.movie, .image]
        panel.allowsMultipleSelection = true
        panel.directoryURL = root.appendingPathComponent("footage")
        guard let urls = ModalCenter.shared.open(panel, name: "import-media"), !urls.isEmpty else { return }
        importFiles(urls, kind: kind, trackID: trackID, at: nil)
    }

    /// Imports files and places them one after another on `trackID` (the main video layer, or Music for audio,
    /// when nil) from `frame` (the usual insertion point when nil). Used by Import and by dropping files on the
    /// timeline; the kind comes from each file's type unless given.
    func importFiles(_ urls: [URL], kind: String? = nil, trackID: String?, at frame: Int?) {
        guard let root = fileURL?.deletingLastPathComponent(), !urls.isEmpty else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                var planner = LayerPlanner(project)
                var at = frame
                var mediaIDs: [String] = []
                for url in urls {
                    let fileKind = kind == "video" && StillImageMovie.isImage(url) ? "image" : kind ?? Self.kind(of: url)
                    let target = try trackID ?? session.defaultTrackID(forKind: fileKind)
                    let start = at ?? project.insertionFrame(trackID: target, playhead: playhead)
                    var imported = try await Self.importedMedia(url: url, kind: fileKind, projectFPS: project.fps, root: root)
                    let existing = planner.project.existingMedia(like: imported.media)
                    DebugLog.write(
                        .`import`, "\(url.lastPathComponent) → \(mediaSummary(imported.media)) timelineFrames=\(imported.frames) "
                            + "target=\(target) at=\(start)" + (existing.map { " reusing \($0.id)" } ?? ""))
                    if let existing {
                        imported.media = existing
                    } else {
                        try planner.add([.addMedia(imported.media)])
                        mediaIDs.append(imported.media.id)
                    }
                    try planner.placeMedia(imported.media, on: target, at: start, duration: imported.frames)
                    at = start + imported.frames
                }
                try session.commitPlan(planner, label: "Import footage", author: .user, baseRevision: nil)
                requestProxiesAfterImport(mediaIDs, author: .user)
                emitMediaImported(mediaIDs, author: .user)
                let linked = project.tracks.flatMap(\.items).filter { $0.fields["linkedAudio"] != nil }.count
                DebugLog.write(.`import`, "done; items with linked audio=\(linked) layers: \(layoutSummary())")
            } catch {
                DebugLog.error(.`import`, "import failed", error: error)
                message = error.localizedDescription
            }
        }
    }

    /// Files dropped on the Media panel (#408): added to the project like `media import` without `--place` (media
    /// already in the project is reused), as one undoable edit.
    func importFilesToMedia(_ urls: [URL]) {
        guard let root = fileURL?.deletingLastPathComponent(), !urls.isEmpty else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                var planner = LayerPlanner(project)
                var mediaIDs: [String] = []
                for url in urls {
                    let imported = try await Self.importedMedia(url: url, kind: Self.kind(of: url), projectFPS: project.fps, root: root)
                    guard planner.project.existingMedia(like: imported.media) == nil else { continue }
                    try planner.add([.addMedia(imported.media)])
                    mediaIDs.append(imported.media.id)
                }
                guard !mediaIDs.isEmpty else { return }
                try session.commitPlan(planner, label: "Import media", author: .user, baseRevision: nil)
                requestProxiesAfterImport(mediaIDs, author: .user)
                emitMediaImported(mediaIDs, author: .user)
            } catch {
                message = error.localizedDescription
            }
        }
    }

    /// `media import` of a folder from the app (Create project's footage): the session's folder import.
    func importFolder(
        _ folder: URL, root: URL, arguments: CommandArguments, author: Author, only: [URL]? = nil
    ) async throws -> JSONValue {
        try await session.importFolder(folder, root: root, arguments: arguments, author: author, only: only)
    }

    static func isFolder(_ url: URL) throws -> Bool { try ProjectSession.isFolder(url) }

    /// The media kind a file's type suggests: audio, image or video.
    static func kind(of url: URL) -> String { ProjectSession.kind(of: url) }

    static func importedImage(url: URL, projectFPS: FrameRate, root: URL) throws -> (media: Media, frames: Int) {
        try ProjectSession.importedImage(url: url, projectFPS: projectFPS, root: root)
    }

    static func importedMedia(
        url: URL, kind: String, projectFPS: FrameRate, root: URL
    ) async throws -> (media: Media, frames: Int) {
        try await ProjectSession.importedMedia(url: url, kind: kind, projectFPS: projectFPS, root: root)
    }

    static func relativePath(_ url: URL, root: URL) -> String { ProjectSession.relativePath(url, root: root) }
}
