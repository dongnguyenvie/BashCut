import AVFoundation
import BashCutAutomation
import BashCutEngine
import BashCutProject
import BashCutServices
import Foundation

/// Speed ramps (Inspector › Speed › Curve, the clip menu, `clip speed-curve`) and Reverse (`clip reverse`).
extension ProjectSession {
    /// Gives a clip (and its linked sound) a speed ramp, or removes it with nil, as one undoable edit.
    @discardableResult
    public func setClipSpeedCurve(
        _ curve: SpeedCurve?, item id: String? = nil, keepDuration: Bool = false, author: Author = .user,
        baseRevision: Int? = nil
    ) throws -> Int {
        guard let id = id ?? selectedID else { throw ProjectError.invalid("Select a clip to change its speed") }
        let label = curve == nil ? "Remove speed curve" : "Speed curve"
        return try commit(
            .setSpeedCurve(item: id, curve: curve, keepDuration: keepDuration), label: label, author: author,
            baseRevision: baseRevision)
    }

    /// The preset whose points match the clip's curve, if any.
    public func speedCurvePreset(of item: Item) -> String? {
        guard let curve = item.speedCurve else { return nil }
        return SpeedCurve.presets.first { SpeedCurve.preset($0.id) == curve }?.id ?? "custom"
    }

    /// Where a reversed copy of `media`'s frames `[sourceIn, sourceIn + frames)` goes: `<project>/reversed/`, named
    /// after the original file so the clip still reads as it.
    public static func reversedPath(media: Media, sourceIn: Int, frames: Int) -> String {
        media.reversedPath(sourceIn: sourceIn, frames: frames)
    }

    /// Renders the reversed copy a clip or an effect's `reverse` step needs to `need.path`, and returns its media
    /// (reusing the ID of project media already at that path).
    public func renderReversedCopy(_ need: EffectReverseNeeded, reporter: JobReporter) async throws -> Media {
        guard let root = fileURL?.deletingLastPathComponent() else { throw ProjectError.invalid("Save the project first") }
        let media = need.media
        let source = try MediaPathResolver.resolve(media.path, projectRoot: root, workspaceRoot: workspace)
        let range = Double(need.sourceIn) / media.fps.value...Double(need.sourceIn + need.frames) / media.fps.value
        reporter.detail("Reversing")
        let output = try await MediaReverser.reverse(
            source: source, range: range, to: root.appendingPathComponent(need.path), fps: media.fps.value,
            progress: { value in Task { @MainActor in reporter.progress(value, detail: nil) } })
        var fields = media.fields
        fields["id"] = .string(project.media.first { $0.path == need.path }?.id ?? UUID().uuidString)
        fields["path"] = .string(need.path)
        fields["frames"] = .integer(output.frames)
        fields["hasAudio"] = .bool(output.hasAudio)
        fields["reverseOf"] = .string(media.id)
        return Media(fields: fields)
    }

    /// Plays a clip (and its linked sound) backwards: renders a reversed copy of the source it uses, then points the
    /// clip at it. Reversing a reversed clip points it back at the original. Runs as a job; the edit is one undo step.
    public func reverseClip(_ id: String? = nil, author: Author = .user) throws -> String {
        guard let root = fileURL?.deletingLastPathComponent() else { throw ProjectError.invalid("Save the project first") }
        guard let id = id ?? selectedID, let item = project.tracks.flatMap(\.items).first(where: { $0.id == id }),
            let media = project.media.first(where: { $0.id == item.mediaID })
        else { throw ProjectError.invalid("Select a clip with media to reverse") }
        guard item.fields["freezeFrame"] == nil else { throw ProjectError.invalid("A freeze frame cannot be reversed") }
        guard media.kind != "audio", media.kind != "image" else {
            throw ProjectError.invalid("Reverse works on video clips")
        }
        let consumed = item.reverseSourceFrames(media: media, fps: project.fps)
        if let original = item.fields["reversed"]?.object, let originalID = original["media"]?.string,
            let originalIn = original["in"]?.int, let frames = original["frames"]?.int,
            project.media.contains(where: { $0.id == originalID })
        {
            // Back to the original: the reversed copy's frame r is original frame (in + frames - 1 - r).
            let back = max(originalIn, originalIn + frames - (item.sourceIn + consumed))
            try commit(
                .setSource(item: id, media: originalID, sourceIn: back, reversed: nil), label: "Reverse clip", author: author)
            return ""
        }
        _ = try MediaPathResolver.resolve(media.path, projectRoot: root, workspaceRoot: workspace)
        let relative = Self.reversedPath(media: media, sourceIn: item.sourceIn, frames: consumed)
        let destination = root.appendingPathComponent(relative)
        let generation = generation
        return jobs.start("clip.reverse", author: author, detail: URL(fileURLWithPath: media.path).lastPathComponent,
            work: { [weak self] reporter in
                guard let self else { throw CancellationError() }
                var reversedMedia = self.project.media.first { $0.path == relative }
                let existing = reversedMedia
                if reversedMedia == nil || !FileManager.default.fileExists(atPath: destination.path) {
                    reversedMedia = try await self.renderReversedCopy(
                        EffectReverseNeeded(media: media, sourceIn: item.sourceIn, frames: consumed, path: relative),
                        reporter: reporter)
                }
                guard let reversedMedia else { throw CancellationError() }
                try self.ensureGeneration(generation)
                let frames = reversedMedia.frames
                // The clip's last used frame becomes the copy's first.
                let start = max(0, frames - consumed)
                var operations: [EditOperation] = []
                if existing == nil { operations.append(.addMedia(reversedMedia)) }
                operations.append(.setSource(
                    item: id, media: reversedMedia.id, sourceIn: start,
                    reversed: .object(["media": .string(media.id), "in": .integer(item.sourceIn), "frames": .integer(consumed)])))
                let revision = try self.commit(
                    .group(label: "Reverse clip", author: author, ops: operations), label: "Reverse clip", author: author)
                return .object(["rev": .integer(revision), "item": .string(id), "media": .string(reversedMedia.id)])
            }, finished: { [weak self] outcome in
                guard case .failure(let error) = outcome, !JobCenter.isCancellation(error) else { return }
                self?.host?.notify(error.localizedDescription)
            })
    }

    /// Throws when the project was reverted or reopened since `generation`, so a job's late edit is dropped.
    private func ensureGeneration(_ generation: UUID) throws {
        guard generation == self.generation else { throw CancellationError() }
    }

    func registerRampCommands(_ commands: inout SessionCommands) {
        commands.handleAuthored("clip.speed-curve") { session, arguments, author in
            let id = arguments.optionalString("item") ?? session.selectedID
            guard let id else { throw RPCFailure(-32602, "Give an item or select a clip first") }
            let curve: SpeedCurve?
            do { curve = try Self.curve(preset: arguments.optionalString("preset"), points: arguments.optionalString("points")) } catch {
                throw RPCFailure.from(error, fallbackCode: -32602)
            }
            let before = session.project.tracks.flatMap(\.items).first { $0.id == id }?.duration
            let revision = try session.setClipSpeedCurve(
                curve, item: id, keepDuration: arguments.bool("keepDuration"), author: author,
                baseRevision: try arguments.int("baseRev"))
            let item = session.project.tracks.flatMap(\.items).first { $0.id == id }
            return .object([
                "rev": .integer(revision), "item": .string(id), "speed": .number(item?.speed ?? 1),
                "duration": item.map { .integer($0.duration) } ?? .null, "curve": item?.speedCurve?.json ?? .null,
                "shortened": .bool(Self.shortened(before: before, after: item?.duration, keepDuration: arguments.bool("keepDuration"))),
            ])
        }
        commands.handleAuthored("clip.freeze") { session, arguments, author in
            let id = arguments.optionalString("item") ?? session.selectedID
            guard let id else { throw RPCFailure(-32602, "Give an item or select a clip first") }
            let frozen: (revision: Int, source: Int?)
            do {
                frozen = try session.freezeClip(
                    id, atFrame: arguments.optionalInt("atFrame"), off: arguments.bool("off"), author: author,
                    baseRevision: try arguments.int("baseRev"))
            } catch let failure as RPCFailure { throw failure } catch {
                throw RPCFailure.from(error, fallbackCode: -32602)
            }
            return .object([
                "rev": .integer(frozen.revision), "item": .string(id),
                "freezeFrame": frozen.source.map(JSONValue.integer) ?? .null,
            ])
        }
        commands.handleAuthored("clip.reverse") { session, arguments, author in
            let id = arguments.optionalString("item") ?? session.selectedID
            let job = try session.reverseClip(id, author: author)
            if job.isEmpty { return .object(["rev": .integer(session.project.revision), "restored": .bool(true)]) }
            return .object(["job": .string(job), "state": .string("running")])
        }
    }

    /// A preset name ("none" removes the curve) or JSON points (`[[t, speed], …]` or `[{"t":…,"speed":…}, …]`).
    public static func curve(preset: String?, points: String?) throws -> SpeedCurve? {
        if let points {
            guard let value = try? JSONDecoder().decode(JSONValue.self, from: Data(points.utf8)), case .array(let list) = value else {
                throw ProjectError.invalid("points must be a JSON array such as [[0,1],[0.5,3],[1,1]]")
            }
            let objects: [JSONValue] = list.map { point in
                if case .array(let pair) = point, pair.count == 2 { return .object(["t": pair[0], "speed": pair[1]]) }
                return point
            }
            return try SpeedCurve(json: .array(objects))
        }
        guard let preset, preset != "none" else { return nil }
        guard let curve = SpeedCurve.preset(preset) else {
            throw ProjectError.invalid("Unknown preset \(preset); use " + SpeedCurve.presets.map(\.id).joined(separator: ", "))
        }
        return curve
    }

    /// Holds one source frame of a video clip for its whole length (`clip freeze`), as one undo step: the frame the
    /// clip shows at the timeline frame `atFrame` (the playhead by default), or removes the freeze with `off`.
    /// Returns the revision and the source frame held (nil when removed).
    @discardableResult
    public func freezeClip(
        _ id: String? = nil, atFrame: Int? = nil, off: Bool = false, author: Author = .user, baseRevision: Int? = nil
    ) throws -> (revision: Int, source: Int?) {
        guard let id = id ?? selectedID,
            let track = project.tracks.first(where: { $0.items.contains { $0.id == id } }),
            let item = track.items.first(where: { $0.id == id })
        else { throw ProjectError.invalid("Select a video clip to freeze") }
        if off {
            guard item.fields["freezeFrame"] != nil else { throw ProjectError.invalid("\(id) has no freeze frame") }
            let revision = try commit(
                .setProperties(item: id, patch: ["freezeFrame": .null]), label: "Remove freeze frame", author: author,
                baseRevision: baseRevision)
            return (revision, nil)
        }
        guard track.kind == TrackKind.video, let media = project.media.first(where: { $0.id == item.mediaID }),
            media.kind == "video"
        else { throw ProjectError.invalid("\(id) is not a video clip; only video clips can freeze") }
        let frame = atFrame ?? playhead
        guard (item.at..<item.end).contains(frame) else {
            throw ProjectError.invalid(
                atFrame == nil
                    ? String(localized: "Move the playhead inside the selected video clip.")
                    : "Frame \(frame) is outside \(id) (\(item.at)–\(item.end - 1))")
        }
        // A frozen clip shows its held frame; freezing it again picks from its unfrozen source.
        var unfrozen = item
        unfrozen.fields["freezeFrame"] = nil
        let source = unfrozen.sourceFrame(at: frame - item.at, media: media, fps: project.fps)
        let revision = try commit(
            .setProperties(item: id, patch: ["freezeFrame": .integer(source)]), label: "Freeze frame", author: author,
            baseRevision: baseRevision)
        return (revision, source)
    }
}
