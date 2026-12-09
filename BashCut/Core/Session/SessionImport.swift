import AVFoundation
import BashCutAutomation
import BashCutEngine
import BashCutProject
import BashCutServices
import CoreMedia
import Foundation
import UniformTypeIdentifiers

/// `media.import` (spec 15 §7.1, #758): adds a file or a folder of files to the project, in the app or headless, so
/// a headless batch can import its inputs. Preview proxies and plugin events go through the host.
extension ProjectSession {
    func registerImportCommands(_ commands: inout SessionCommands) {
        commands.handleAuthored("media.import") { session, arguments, author in
            try await session.importCommand(arguments, author: author)
        }
    }

    /// `media.import` of one file (optionally placed) or a folder.
    public func importCommand(_ arguments: CommandArguments, author: Author) async throws -> JSONValue {
        guard let root = projectRoot else { throw RPCFailure(-32602, "Open a saved project first") }
        let path = try arguments.string("path")
        let url = URL(fileURLWithPath: path, relativeTo: root).standardizedFileURL
        if try Self.isFolder(url) { return try await importFolder(url, root: root, arguments: arguments, author: author) }
        let kind = arguments.optionalString("kind") ?? Self.kind(of: url)
        let base = try arguments.int("baseRev")
        var imported = try await Self.importedMedia(url: url, kind: kind, projectFPS: project.fps, root: root)
        let existing = project.existingMedia(like: imported.media)
        DebugLog.write(
            .`import`, "\(url.lastPathComponent) → \(mediaSummary(imported.media)) (automation)"
                + (existing.map { " reusing \($0.id)" } ?? ""))
        var planner = LayerPlanner(project)
        let (license, provenance) = Self.mediaRights(arguments)
        if let existing {
            imported.media = existing
            // Rights given again for media already here are recorded on it (P2-H8).
            if license != nil || provenance != nil {
                try planner.add([.setMediaRights(media: existing.id, license: license, provenance: provenance)])
            }
        } else {
            if let license { imported.media.fields["license"] = license }
            if let provenance { imported.media.fields["provenance"] = provenance }
            try planner.add([.addMedia(imported.media)])
        }
        var result: [String: JSONValue] = ["media": .string(imported.media.id), "existing": .bool(existing != nil)]
        if arguments.bool("place") {
            let trackID = try arguments.optionalString("track") ?? defaultTrackID(forKind: imported.media.kind)
            let itemID = UUID().uuidString
            try planner.placeMedia(
                imported.media, on: trackID,
                at: arguments.optionalInt("atFrame") ?? project.insertionFrame(trackID: trackID, playhead: playhead),
                duration: imported.frames, itemID: itemID)
            result["item"] = .string(itemID)
        }
        // Reusing media without placing it is an empty plan: it keeps the revision (#347).
        result["rev"] = .integer(try commitPlan(planner, label: "Import media", author: author, baseRevision: base))
        // Waits for the probe only: an agent sees `converting` (with the job to wait for) when this Mac cannot
        // decode the video, also when importing such media again.
        if let proxy = await host?.importedMediaProxies([imported.media.id], author: author).first {
            result["proxy"] = proxy
        }
        if existing == nil { emitMediaImported([imported.media.id], author: author) }
        if let item = result["item"]?.string {
            result["track"] = project.tracks.first { $0.items.contains { $0.id == item } }.map { .string($0.id) }
            result["linkedAudio"] = project.tracks.flatMap(\.items).first { $0.id == item }?.fields["linkedAudio"] ?? .null
        }
        return .object(result)
    }

    /// `media.import` of a folder: every video, audio and image file directly inside it, in name order, as one edit
    /// (files already in the project are reused); nothing is placed.
    public func importFolder(
        _ folder: URL, root: URL, arguments: CommandArguments, author: Author, only: [URL]? = nil
    ) async throws -> JSONValue {
        guard !arguments.bool("place") else { throw RPCFailure(-32602, "place takes one file; import the folder, then place") }
        let files = try only ?? Self.mediaFiles(in: folder)
        guard !files.isEmpty else { throw RPCFailure(-32602, "No video, audio or image files in \(folder.path)") }
        let (license, provenance) = Self.mediaRights(arguments)
        let forcedKind = arguments.optionalString("kind")
        var planner = LayerPlanner(project)
        var rows: [JSONValue] = []
        var added: [String] = []
        for url in files {
            let kind = forcedKind ?? Self.kind(of: url)
            var imported: (media: Media, frames: Int)
            do {
                let result = try await Self.importedMedia(url: url, kind: kind, projectFPS: project.fps, root: root)
                imported = (result.media, result.frames)
            } catch {
                rows.append(.object(["path": .string(url.lastPathComponent), "error": .string(error.localizedDescription)]))
                continue
            }
            let existing = planner.project.existingMedia(like: imported.media)
            if let existing {
                imported.media = existing
                if license != nil || provenance != nil {
                    try planner.add([.setMediaRights(media: existing.id, license: license, provenance: provenance)])
                }
            } else {
                if let license { imported.media.fields["license"] = license }
                if let provenance { imported.media.fields["provenance"] = provenance }
                try planner.add([.addMedia(imported.media)])
                added.append(imported.media.id)
            }
            rows.append(.object([
                "path": .string(url.lastPathComponent), "media": .string(imported.media.id), "kind": .string(imported.media.kind),
                "seconds": .number((imported.media.durationSeconds * 100).rounded() / 100), "existing": .bool(existing != nil),
            ]))
        }
        DebugLog.write(.`import`, "folder \(folder.lastPathComponent): \(files.count) files, \(added.count) new (automation)")
        let revision = try commitPlan(planner, label: "Import folder", author: author, baseRevision: try arguments.int("baseRev"))
        let proxies = added.isEmpty ? [] : await host?.importedMediaProxies(added, author: author) ?? []
        if !added.isEmpty { emitMediaImported(added, author: author) }
        return .object([
            "rev": .integer(revision), "files": .array(rows), "added": .integer(added.count),
            "converting": .array(proxies.filter { $0.object["status"]?.string == "converting" }),
        ])
    }

    /// Tells plugins subscribed to `media.imported` about new media.
    public func emitMediaImported(_ mediaIDs: [String], author: Author) {
        host?.pluginEvent(.mediaImported, [
            "author": .string(author.rawValue),
            "media": .array(project.media.filter { mediaIDs.contains($0.id) }.map { .object($0.fields) }),
        ])
    }

    /// The video, audio and image files directly inside `folder`, in name order.
    nonisolated static func mediaFiles(in folder: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]
        ).filter { url in
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                let type = UTType(filenameExtension: url.pathExtension)
            else { return false }
            return type.conforms(to: .audiovisualContent) || type.conforms(to: .image)
        }.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    /// Whether `url` is a folder; throws when nothing is there.
    public nonisolated static func isFolder(_ url: URL) throws -> Bool {
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) else {
            throw RPCFailure(-32602, "No file at \(url.path)")
        }
        return isFolder.boolValue
    }

    /// `license` (text, or a JSON object) and `provenance` from `media import`'s rights options; nil when not given.
    public nonisolated static func mediaRights(_ arguments: CommandArguments) -> (license: JSONValue?, provenance: JSONValue?) {
        let license = arguments.optionalString("license").map { LicenseTerms.argument($0) }
        let provenance = Provenance.from(
            origin: arguments.optionalString("origin"), sourceUrl: arguments.optionalString("source"),
            author: arguments.optionalString("author"))
        return (license, provenance)
    }

    /// The media kind a file's type suggests: audio, image or video.
    public nonisolated static func kind(of url: URL) -> String {
        if StillImageMovie.isImage(url) { return "image" }
        return UTType(filenameExtension: url.pathExtension)?.conforms(to: .audio) == true ? "audio" : "video"
    }

    /// An image: its oriented size, the project frame rate and `Media.imageMaximumSeconds` of frames, placed for
    /// `Media.imageDefaultSeconds`.
    public nonisolated static func importedImage(url: URL, projectFPS: FrameRate, root: URL) throws -> (media: Media, frames: Int) {
        guard let size = StillImageMovie.pixelSize(of: url) else {
            throw ProjectError.invalid("Cannot read the image \(url.lastPathComponent)")
        }
        let fields: [String: JSONValue] = [
            "id": .string(UUID().uuidString), "path": .string(relativePath(url, root: root)), "kind": .string("image"),
            "fps": projectFPS.json, "frames": .integer(Int(Media.imageMaximumSeconds * projectFPS.value)),
            "hasAudio": .bool(false), "width": .integer(Int(size.width)), "height": .integer(Int(size.height)),
        ]
        let media = Media(fields: fields)
        return (media, media.placementFrames(in: projectFPS))
    }

    /// The media record of a file and how many project frames it lasts.
    public nonisolated static func importedMedia(
        url: URL, kind: String, projectFPS: FrameRate, root: URL
    ) async throws -> (media: Media, frames: Int) {
        if kind == "image" { return try importedImage(url: url, projectFPS: projectFPS, root: root) }
        let asset = AVURLAsset(url: url)
        let video = try await asset.loadTracks(withMediaType: .video).first
        let audio = try await asset.loadTracks(withMediaType: .audio)
        guard kind == "audio" || video != nil else { throw ProjectError.invalid("No video track") }
        let nominal = try await video?.load(.nominalFrameRate) ?? Float(projectFPS.value)
        let fps = normalizedFrameRate(nominal)
        let sourceFrames = try await MediaFrames.sourceFrames(of: asset, fps: fps)
        let frames = Int((Double(sourceFrames) / fps.value * projectFPS.value).rounded(.down))
        guard frames > 0 else { throw ProjectError.invalid("Video is too short") }
        let id = UUID().uuidString
        var fields: [String: JSONValue] = [
            "id": .string(id), "path": .string(relativePath(url, root: root)),
            "kind": .string(kind), "fps": fps.json, "frames": .integer(sourceFrames),
            "hasAudio": .bool(!audio.isEmpty),
        ]
        if let video {
            let size = try await video.load(.naturalSize)
            let transform = try await video.load(.preferredTransform)
            let transformed = size.applying(transform)
            fields["width"] = .integer(Int(abs(transformed.width).rounded()))
            fields["height"] = .integer(Int(abs(transformed.height).rounded()))
            // A movie with an alpha channel (a rendered graphic) is shown with its transparency, like a video sticker.
            if (try? await video.load(.formatDescriptions))?.contains(where: hasAlpha) == true { fields["alpha"] = .bool(true) }
        }
        return (Media(fields: fields), frames)
    }

    /// Whether a video format carries an alpha channel (a rendered graphic or sticker movie).
    public nonisolated static func hasAlpha(_ description: CMFormatDescription) -> Bool {
        if let flag = CMFormatDescriptionGetExtension(
            description, extensionKey: kCMFormatDescriptionExtension_ContainsAlphaChannel) as? Bool, flag
        {
            return true
        }
        let codec = CMFormatDescriptionGetMediaSubType(description)
        guard codec == kCMVideoCodecType_AppleProRes4444 || codec == kCMVideoCodecType_AppleProRes4444XQ else {
            return false
        }
        let depth = CMFormatDescriptionGetExtension(description, extensionKey: kCMFormatDescriptionExtension_Depth) as? Int
        return depth == 32
    }

    private nonisolated static func normalizedFrameRate(_ nominal: Float) -> FrameRate {
        if abs(nominal - 29.97) < 0.02 { return FrameRate() }
        if abs(nominal - 59.94) < 0.02 { return FrameRate(60000, 1001) }
        if abs(nominal - 23.976) < 0.02 { return FrameRate(24000, 1001) }
        return FrameRate(max(1, Int(nominal.rounded())), 1)
    }
}
