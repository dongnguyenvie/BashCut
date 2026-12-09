import AVFoundation
import BashCutAutomation
import BashCutEditor
import BashCutEngine
import BashCutProject
import BashCutServices
import Foundation

/// Library file work: off the main actor, one job at a time, so two changes never interleave their reads and
/// writes of `library.json` and `usage.json`. Copying and hashing a file of up to 1 GB, packs and stats run here.
public actor LibraryWorker {
    public static let shared = LibraryWorker()

    public func run<T: Sendable>(_ work: @Sendable () throws -> T) throws -> T { try work() }
}

/// The library items edits use (text presets, looks, sounds), the selected item, and small helpers both hosts share.
public extension ProjectSession {
    /// The user library lives in `BashCut/Library` here.
    static let libraryApplicationSupport = FileManager.default.urls(
        for: .applicationSupportDirectory, in: .userDomainMask)[0]

    /// Project, user, plugin (packs of plugins that may run now, #81; none headless) and built-in items.
    var libraryCatalog: LibraryCatalog {
        let plugin = host?.pluginLibrary ?? (items: [], roots: [:])
        return LibraryCatalog(
            plugin: plugin.items, pluginRoots: plugin.roots,
            user: .user(applicationSupport: Self.libraryApplicationSupport),
            project: fileURL.map { .project(root: $0.deletingLastPathComponent()) })
    }

    /// Usage counts and the project's Recent list are best effort and written in the background: a failed write
    /// never fails the edit.
    func recordLibraryUse(_ item: LibraryItem) {
        let catalog = libraryCatalog
        Task {
            do {
                try await LibraryWorker.shared.run { try catalog.recordUse(item) }
                host?.libraryDidChange()
            } catch {
                DebugLog.error(.library, "usage not saved", error: error)
            }
        }
    }

    /// A text preset item's preset, text, style and animation. A preset that carries its font file (saved from a
    /// project font) brings the font into this project first, so it draws the same here as where it was saved.
    func textPreset(_ item: LibraryItem) throws -> LibraryTextPreset {
        let preset: LibraryTextPreset
        do { preset = try LibraryTextPreset(params: item.params, label: item.reference) } catch {
            throw RPCFailure.from(error, fallbackCode: -32602)
        }
        if let name = preset.textStyle["font"]?.string, let file = libraryCatalog.fileURL(of: item),
            let root = fileURL?.deletingLastPathComponent(), ProjectFonts.file(named: name, projectRoot: root) == nil
        {
            do {
                if try !ProjectFonts.adopt(file, name: name, projectRoot: root).isEmpty {
                    DebugLog.write(.project, "font added from text preset \(item.reference): \(name)")
                    host?.projectFontAdded(root: root)
                }
            } catch {
                throw RPCFailure(
                    -32603, "Could not add the font \(name) of \(item.reference): \(error.localizedDescription)")
            }
        }
        return preset
    }

    /// Project media for the sound file of the library item `source` (an audio item, or a preset with its own
    /// sound). A file from outside the project is copied into `folder` (`sfx` or `music`) first, named by its content
    /// so the same sound is copied once, and a file already in use reuses its media.
    func librarySoundMedia(_ source: LibraryItem, folder: String = "sfx") async throws -> Media {
        let catalog = libraryCatalog
        guard let root = fileURL?.deletingLastPathComponent() else {
            throw RPCFailure(-32602, "Save the project before adding a sound from the library")
        }
        guard let file = catalog.fileURL(of: source) else { throw RPCFailure(-32602, "\(source.reference) has no file") }
        let digest = source.scope.isWritable ? source["fileSHA256"]?.string : nil
        let url = try await LibraryWorker.shared.run {
            try LibraryAudio.projectCopy(of: file, root: root, folder: folder, sha256: digest)
        }
        let seconds = try await Self.soundSeconds(url, label: source.reference)
        let frames = Int((seconds * project.fps.value).rounded(.down))
        guard frames > 0 else { throw RPCFailure(-32602, "\(source.reference) is too short") }
        var fields: [String: JSONValue] = [
            "id": .string(UUID().uuidString), "path": .string(Self.relativePath(url, root: root)),
            "kind": .string("audio"), "fps": project.fps.json, "frames": .integer(frames), "hasAudio": .bool(true),
        ]
        if source.kind == .audio { fields[TransitionPreset.soundLibraryField] = .string(source.reference) }
        fields.merge(LibraryEdit.rights(source)) { _, rights in rights }
        fields.merge(LibraryEdit.label(source)) { _, label in label }
        let media = Media(fields: fields)
        return project.existingMedia(like: media) ?? media
    }

    /// The length of a sound file in seconds; throws when it has no sound.
    nonisolated static func soundSeconds(_ url: URL, label: String) async throws -> Double {
        let asset = AVURLAsset(url: url)
        let duration: CMTime
        let tracks: [AVAssetTrack]
        do {
            duration = try await asset.load(.duration)
            tracks = try await asset.loadTracks(withMediaType: .audio)
        } catch {
            throw RPCFailure(-32602, "\(label) is not a sound file BashCut can read")
        }
        guard !tracks.isEmpty, duration.seconds.isFinite, duration.seconds > 0 else {
            throw RPCFailure(-32602, "\(label) is too short or has no sound")
        }
        return duration.seconds
    }

    /// `url` as a project media path: relative inside the project folder.
    nonisolated static func relativePath(_ url: URL, root: URL) -> String {
        MediaPathResolver.projectPath(for: url, projectRoot: root)
    }

    // MARK: Selection

    /// The selected item; nil headless.
    var selected: Item? {
        guard let selectedID else { return nil }
        return project.tracks.flatMap(\.items).first { $0.id == selectedID }
    }

    /// The layer of the selected item.
    var selectedItemTrack: Track? {
        guard let selectedID else { return nil }
        return project.tracks.first { $0.items.contains(where: { $0.id == selectedID }) }
    }

    /// Commits bulk operations as one undo step; nothing happens when there are none.
    @discardableResult
    func commitSelection(
        _ operations: [EditOperation], label: String, author: Author, baseRevision: Int? = nil,
        coalescingKey: String? = nil
    ) throws -> Int {
        guard !operations.isEmpty else { return project.revision }
        return try commit(
            operations.count == 1 ? operations[0] : .group(label: label, author: author, ops: operations),
            label: label, author: author, baseRevision: baseRevision, coalescingKey: coalescingKey)
    }

    /// A media line for the debug log.
    func mediaSummary(_ media: Media) -> String {
        "\(media.id.prefix(8)) kind=\(media.kind) hasAudio=\(media.hasAudio.map(String.init) ?? "nil") "
            + "frames=\(media.frames) fps=\(media.fps.value) path=\(media.path)"
    }
}
