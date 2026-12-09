import BashCutAutomation
import BashCutProject
import Foundation

/// Layer editing shared by the timeline UI and automation. Core `LayerPlanner` applies the layer rules:
/// visual layers above audio, one main layer, and occupied ranges spilling onto free or new layers.
extension ProjectSession {
    /// Adds an empty layer where `Project.defaultTrackIndex(kind:)` puts it.
    @discardableResult
    public func addLayer(
        kind: String, role: String? = nil, name: String? = nil, author: Author = .user, baseRevision: Int? = nil
    ) throws -> (revision: Int, trackID: String) {
        let defaultRoles = [
            "video": TrackRole.overlay, TrackKind.adjustment: TrackRole.adjustment, "text": TrackRole.captions,
            "audio": TrackRole.sfx,
        ]
        guard let defaultRole = defaultRoles[kind] else { throw ProjectError.invalid("Unknown layer kind \(kind)") }
        let role = role ?? defaultRole
        guard role != TrackRole.main else { throw ProjectError.invalid("A project has exactly one main layer") }
        var track = Track(id: project.newTrackID(kind: kind), kind: kind, role: role)
        track.name = name ?? "\(role.capitalized) \(project.tracks.filter { $0.role == role }.count + 1)"
        let revision = try commit(
            .addTrack(track: track, atIndex: project.defaultTrackIndex(kind: kind)), label: "Add \(kind) layer",
            author: author, baseRevision: baseRevision)
        return (revision, track.id)
    }

    /// Places media on a layer (the main layer by default) at a frame (the playhead, or the end of a
    /// magnetic layer), spilling onto another layer when that range is occupied.
    @discardableResult
    public func placeMedia(
        _ media: Media, trackID: String? = nil, at frame: Int? = nil, itemID: String = UUID().uuidString,
        range: ClosedRange<Double>? = nil, author: Author = .user, baseRevision: Int? = nil
    ) throws -> (revision: Int, trackID: String) {
        let trackID = try trackID ?? defaultTrackID(forKind: media.kind)
        // A source range (seconds) places only that part (P1-D7); otherwise the whole media.
        let duration = range.map { Int((($0.upperBound - $0.lowerBound) * project.fps.value).rounded()) }
            ?? media.placementFrames(in: project.fps)
        let sourceIn = range.map { Int(($0.lowerBound * media.fps.value).rounded(.down)) } ?? 0
        guard duration > 0 else { throw ProjectError.invalid("Media is too short") }
        var planner = LayerPlanner(project)
        try planner.placeMedia(
            media, on: trackID, at: frame ?? project.insertionFrame(trackID: trackID, playhead: playhead),
            duration: duration, itemID: itemID, sourceIn: sourceIn)
        let revision = try commitPlan(planner, label: "Insert media", author: author, baseRevision: baseRevision)
        let used = project.tracks.first { $0.items.contains { $0.id == itemID } }?.id ?? trackID
        let audio = project.tracks.first { $0.items.contains { $0.id == itemID + "-audio" } }?.id
        DebugLog.write(
            .edit, "place \(mediaSummary(media)) requested=\(trackID) used=\(used)"
                + (used == trackID ? "" : " (SPILLED)")
                + " linkedAudio=\(audio ?? "none (needs video layer, hasAudio=true and a dialogue layer)")")
        return (revision, used)
    }

    /// The layer media goes on when none is named: music for sound, Main for pictures (as Import does).
    public func defaultTrackID(forKind kind: String) throws -> String {
        try (kind == "audio" ? project.requireTrack(role: TrackRole.music)
            : project.requireTrack(role: TrackRole.main, kind: "video")).id
    }

    /// Moves an item and its linked partner, spilling onto free or new layers instead of overlapping.
    @discardableResult
    public func moveItem(
        _ itemID: String, to trackID: String, at frame: Int, author: Author = .user, baseRevision: Int? = nil
    ) throws -> (revision: Int, trackID: String) {
        var planner = LayerPlanner(project)
        try planner.move(itemID, to: trackID, at: frame)
        let revision = try commitPlan(planner, label: "Move clip", author: author, baseRevision: baseRevision)
        let used = project.tracks.first { $0.items.contains { $0.id == itemID } }?.id ?? trackID
        DebugLog.write(
            .edit, "move \(itemID) requested=\(trackID)@\(frame) used=\(used)" + (used == trackID ? "" : " (SPILLED)"))
        return (revision, used)
    }

    @discardableResult
    public func commitPlan(_ planner: LayerPlanner, label: String, author: Author, baseRevision: Int?) throws -> Int {
        let operations = planner.operations
        let operation = operations.count == 1 ? operations[0] : .group(label: label, author: author, ops: operations)
        return try commit(operation, label: label, author: author, baseRevision: baseRevision)
    }

    /// Deletes the gap containing `frame` on `trackID` (the main layer by default).
    @discardableResult
    public func closeGap(
        at frame: Int, trackID: String? = nil, author: Author = .user, baseRevision: Int? = nil
    ) throws -> Int {
        let trackID = try trackID ?? project.requireTrack(role: TrackRole.main, kind: "video").id
        let operation = try project.closingGap(on: trackID, containing: frame)
        return try commit(operation, label: "Delete gap", author: author, baseRevision: baseRevision)
    }

    /// Renames a layer (double-click in the layer header) as one undoable edit.
    @discardableResult
    public func renameLayer(_ trackID: String, to name: String, author: Author = .user) throws -> Int {
        guard let track = project.tracks.first(where: { $0.id == trackID }) else {
            throw ProjectError.invalid("Unknown layer \(trackID)")
        }
        return try commit(
            .setTrackProperties(track: trackID, patch: ["name": .string(name)]), label: "Rename \(track.name)",
            author: author)
    }

    /// Sets a layer's hidden, muted or locked switch (nil leaves it as is) as one undoable edit.
    @discardableResult
    public func setLayerSwitches(
        _ trackID: String, hidden: Bool? = nil, muted: Bool? = nil, locked: Bool? = nil, language: String? = nil,
        author: Author = .user, baseRevision: Int? = nil
    ) throws -> Int {
        guard let track = project.tracks.first(where: { $0.id == trackID }) else {
            throw ProjectError.invalid("Unknown layer \(trackID)")
        }
        var patch: [String: JSONValue] = [:]
        if let hidden { patch["hidden"] = .bool(hidden) }
        if let muted { patch["muted"] = .bool(muted) }
        if let locked { patch["locked"] = .bool(locked) }
        if let language { patch["language"] = language == "none" ? .null : .string(language) }
        guard !patch.isEmpty else { throw ProjectError.invalid("Pass --hidden, --muted, --locked or --language") }
        let label: String
        if let language {
            label = "Language of \(track.name): \(language)"
        } else if let locked {
            label = locked ? "Lock \(track.name)" : "Unlock \(track.name)"
        } else if let hidden {
            label = hidden ? "Hide \(track.name)" : "Show \(track.name)"
        } else {
            label = muted == true ? "Mute \(track.name)" : "Unmute \(track.name)"
        }
        return try commit(
            .setTrackProperties(track: trackID, patch: patch), label: label, author: author, baseRevision: baseRevision)
    }

    func registerLayerCommands(_ commands: inout SessionCommands) {
        commands.handleAuthored("timeline.close-gap") { session, arguments, author in
            let revision = try session.closeGap(
                at: arguments.int("atFrame"), trackID: arguments.optionalString("track"), author: author,
                baseRevision: arguments.int("baseRev"))
            return .object(["rev": .integer(revision)])
        }
        commands.handleAuthored("layers.set") { session, arguments, author in
            let revision = try session.setLayerSwitches(
                arguments.string("track"), hidden: arguments.optionalBool("hidden"),
                muted: arguments.optionalBool("muted"), locked: arguments.optionalBool("locked"),
                language: arguments.optionalString("language"), author: author, baseRevision: arguments.int("baseRev"))
            return .object(["rev": .integer(revision)])
        }
        commands.handleAuthored("layers.add") { session, arguments, author in
            let result = try session.addLayer(
                kind: arguments.string("kind"), role: arguments.optionalString("role"),
                name: arguments.optionalString("name"), author: author, baseRevision: arguments.int("baseRev"))
            return .object(["rev": .integer(result.revision), "track": .string(result.trackID)])
        }
        commands.handleAuthored("media.place") { session, arguments, author in
            let mediaID = try arguments.string("media")
            guard let media = session.project.media.first(where: { $0.id == mediaID }) else {
                throw RPCFailure(-32602, "Unknown media \(mediaID)")
            }
            let itemID = UUID().uuidString
            var range: ClosedRange<Double>?
            if let from = arguments.optionalDouble("from"), let to = arguments.optionalDouble("to") {
                guard from < to else { throw RPCFailure(-32602, "from must be before to") }
                range = from...to
            }
            let result = try session.placeMedia(
                media, trackID: arguments.optionalString("track"), at: arguments.optionalInt("atFrame"),
                itemID: itemID, range: range, author: author, baseRevision: arguments.int("baseRev"))
            return .object(["rev": .integer(result.revision), "item": .string(itemID), "track": .string(result.trackID)])
        }
        commands.handleAuthored("timeline.move-items") { session, arguments, author in
            let ids = try arguments.string("items").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            let all = Set(session.project.tracks.flatMap(\.items).map(\.id))
            if let unknown = ids.first(where: { !all.contains($0) }) { throw RPCFailure(-32602, "Unknown item \(unknown)") }
            let by = arguments.optionalInt("by"), before = arguments.optionalString("before")
            guard (by == nil) != (before == nil) else { throw RPCFailure(-32602, "Give by or before") }
            let operations: [EditOperation]
            if let by {
                operations = try SelectionEdits.shift(ids, by: by, in: session.project)
            } else {
                guard let track = arguments.optionalString("track")
                    ?? session.project.tracks.first(where: { $0.role == TrackRole.main })?.id
                else { throw RPCFailure(-32602, "No magnetic layer") }
                operations = try SelectionEdits.reorder(
                    ids, on: track, before: before == "end" ? nil : before, in: session.project)
            }
            let revision = try session.commitSelection(
                operations, label: "Move clips", author: author, baseRevision: try arguments.int("baseRev"))
            return .object(["rev": .integer(revision), "items": .array(ids.map(JSONValue.string))])
        }
        commands.handleAuthored("timeline.move") { session, arguments, author in
            let result = try session.moveItem(
                arguments.string("item"), to: arguments.string("track"), at: arguments.int("atFrame"),
                author: author, baseRevision: arguments.int("baseRev"))
            return .object(["rev": .integer(result.revision), "track": .string(result.trackID)])
        }
    }
}
