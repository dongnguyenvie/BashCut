import Foundation

/// The timeline item a video layer shows, kept so a frame that cannot be read names the item, its track, its media
/// and the source frame instead of only "code 2".
public struct LayerSource: Sendable, Equatable {
    public var itemID: String
    public var trackID: String
    public var trackName: String
    public var mediaID: String
    public var mediaPath: String
    /// The item's first timeline frame and first source frame.
    public var at: Int
    public var sourceIn: Int
    public var speed: Double
    /// Set when the layer shows one source frame the whole time (freeze frame, transition tail, still image).
    public var heldFrame: Int?
    public var projectFPS: Double
    public var mediaFPS: Double

    public init(
        itemID: String, trackID: String, trackName: String, mediaID: String, mediaPath: String, at: Int, sourceIn: Int,
        speed: Double = 1, heldFrame: Int? = nil, projectFPS: Double, mediaFPS: Double
    ) {
        self.itemID = itemID
        self.trackID = trackID
        self.trackName = trackName
        self.mediaID = mediaID
        self.mediaPath = mediaPath
        self.at = at
        self.sourceIn = sourceIn
        self.speed = speed
        self.heldFrame = heldFrame
        self.projectFPS = projectFPS
        self.mediaFPS = mediaFPS
    }

    /// The source frame shown at timeline `frame`: the picture at the middle of that frame, as the composition samples
    /// it (a speed curve is not followed: the plain speed is used).
    public func sourceFrame(at frame: Int) -> Int {
        if let heldFrame { return heldFrame }
        guard projectFPS > 0 else { return sourceIn }
        let seconds = (Double(frame - at) + 0.5) / projectFPS * speed
        return sourceIn + Int((seconds * mediaFPS).rounded(.down))
    }
}

/// A frame the compositor could not render: which timeline frame, and the layer's item and source frame if known.
public struct RenderFrameError: LocalizedError, Sendable, Equatable {
    public var frame: Int
    public var reason: String
    public var source: LayerSource?

    public init(frame: Int, reason: String, source: LayerSource? = nil) {
        self.frame = frame
        self.reason = reason
        self.source = source
    }

    public var errorDescription: String? {
        var text = "Render failed at project frame \(frame): \(reason)"
        if let source {
            text += " (item \(source.itemID) on track \(source.trackID)"
            if !source.trackName.isEmpty, source.trackName != source.trackID { text += " \"\(source.trackName)\"" }
            text += ", media \(source.mediaID) \(source.mediaPath) source frame \(source.sourceFrame(at: frame)))"
        }
        return text
    }

    /// The same facts as fields, for job status and plugin events.
    public var fields: [String: Any] {
        var fields: [String: Any] = ["frame": frame, "reason": reason]
        if let source {
            fields["itemID"] = source.itemID
            fields["trackID"] = source.trackID
            fields["mediaID"] = source.mediaID
            fields["mediaPath"] = source.mediaPath
            fields["sourceFrame"] = source.sourceFrame(at: frame)
        }
        return fields
    }

    /// The user info of the NSError the compositor finishes a request with; AVFoundation wraps that error, so
    /// `RenderFailures` keeps the typed one for the exporter.
    var userInfo: [String: Any] {
        var info = fields
        info[NSLocalizedDescriptionKey] = errorDescription
        return info
    }
}

/// A video layer drawn without its picture over timeline frames `start..<end`: its source had no frame there.
public struct SkippedLayer: Sendable, Equatable {
    public var start: Int
    public var end: Int
    /// The item and media the layer shows, when known.
    public var source: LayerSource?
    /// The export repeated the layer's last picture here although its source has frames there (`HeldPictures`).
    public var held: Bool

    public init(start: Int, end: Int, source: LayerSource? = nil, held: Bool = false) {
        self.start = start
        self.end = end
        self.source = source
        self.held = held
    }

    /// "Frames 20–29: item a on track v1 drawn without its picture (media m media/a.mov, source frame 26)".
    public var description: String {
        var text = end - start > 1 ? "Frames \(start)–\(end - 1): " : "Frame \(start): "
        guard let source else { return text + "a layer drawn without its picture (source frame missing)" }
        text += "item \(source.itemID) on track \(source.trackID)"
        if !source.trackName.isEmpty, source.trackName != source.trackID { text += " \"\(source.trackName)\"" }
        text += held ? " repeated its last picture, its source frames were not decoded (media " : " drawn without its picture (media "
        text += "\(source.mediaID) \(source.mediaPath), source frame \(source.sourceFrame(at: start)))"
        return text
    }
}

/// One build's render log, shared by all of its instructions: the first frames the compositor failed to render
/// (read by the exporter and frame grabs when AVFoundation reports only a generic failure), and the video layers it
/// drew without their picture.
///
/// A cut a hair off the source's frame grid (a 0.01 s gap, a clip ending one frame past its last picture) leaves a
/// lane without a picture for a frame or two; the compositor then draws the frame without that layer (the layers
/// below, else black) instead of failing. What counts is missing timeline time, not compositor calls: where nothing
/// changes (no tweening, no new source frame) AVFoundation composes one picture and holds it until its next call, so
/// with `holdsSkips` a skip at frame F lasts until the next composed frame, at most to the instruction's end. More
/// than `tolerance` such frames is a broken lane (a whole clip unreadable): the render fails naming the item, where
/// skipping began and how many frames were already drawn without a layer.
public final class RenderFailures: @unchecked Sendable {
    /// Timeline frames an export may draw without one of their layers before it fails.
    public static let defaultTolerance = 12

    /// A lane skipped from `start`; `end` is nil while the picture drawn there may still be held (export only).
    private struct Entry {
        var track: Int32
        var start: Int
        var end: Int?
        /// The instruction's end: the furthest an open skip can be held.
        var limit: Int
        var source: LayerSource?
        var held = false

        var layer: SkippedLayer { SkippedLayer(start: start, end: end ?? start + 1, source: source, held: held) }
    }

    private let lock = NSLock()
    private var recorded: [RenderFrameError] = []
    private var entries: [Entry] = []
    /// Indexes of `entries` still open (their picture may still be held); checked on every composed frame.
    private var open: Set<Int> = []
    /// Timeline frames drawn without at least one layer; two lanes missing on one frame count once.
    private var missing = IndexSet()
    public let tolerance: Int
    /// Whether a skipped picture is held until the next composed frame (an export reads its frames in order) instead
    /// of counting only its own frame (preview and frame grabs jump around the timeline).
    public let holdsSkips: Bool

    public init(tolerance: Int = RenderFailures.defaultTolerance, holdsSkips: Bool = true) {
        self.tolerance = tolerance
        self.holdsSkips = holdsSkips
    }

    /// The log of a preview build: a missing layer picture never stops playback or a frame grab (the frame is drawn
    /// without the layer every time, however many were skipped before), and each skip covers only the frame asked,
    /// so `skips(at:)` tells a grab whether its own frame lost a layer.
    public static func preview() -> RenderFailures { RenderFailures(tolerance: .max, holdsSkips: false) }

    func record(_ error: RenderFrameError) {
        lock.lock()
        defer { lock.unlock() }
        if recorded.count < 8 { recorded.append(error) }
    }

    /// A composed frame at `frame` begins: open skips end here (their picture was held until now), at most at their
    /// instruction's end. Returns the error to fail this frame with once more than `tolerance` frames were skipped.
    func advance(to frame: Int) -> RenderFrameError? {
        lock.lock()
        defer { lock.unlock() }
        guard !open.isEmpty else { return nil }
        var closed: Entry?
        for index in open.sorted() where entries[index].start != frame {
            let start = entries[index].start
            let end = start < frame ? max(start + 1, min(frame, entries[index].limit)) : start + 1
            entries[index].end = end
            missing.insert(integersIn: start..<end)
            open.remove(index)
            closed = entries[index]
        }
        return closed.flatMap(exceeded)
    }

    /// Notes the layer on `track` drawn without its source frame at `error.frame`. Returns nil to go on drawing the
    /// frame without it, else the error to fail the frame with (more than `tolerance` frames skipped). `holdTo` is
    /// the instruction's end frame when the picture may be held there (no tweening); nil when every frame is composed.
    func skip(_ error: RenderFrameError, track: Int32, holdTo limit: Int?) -> RenderFrameError? {
        lock.lock()
        defer { lock.unlock() }
        let frame = error.frame
        let held = holdsSkips ? limit.map { max($0, frame + 1) } : nil
        let index: Int
        if let known = entries.lastIndex(where: { $0.track == track && $0.start <= frame && frame < ($0.end ?? $0.start + 1) }) {
            // Asked again (a retried read, a preview scrub): already noted.
            index = known
        } else if let previous = entries.lastIndex(where: { $0.track == track && $0.end == frame }),
            entries[previous].source?.itemID == error.source?.itemID
        {
            // The lane's skip goes on: one entry, one warning.
            entries[previous].end = held == nil ? frame + 1 : nil
            entries[previous].limit = held ?? frame + 1
            index = previous
        } else {
            entries.append(Entry(
                track: track, start: frame, end: held == nil ? frame + 1 : nil, limit: held ?? frame + 1,
                source: error.source))
            index = entries.count - 1
        }
        if entries[index].end == nil { open.insert(index) }
        missing.insert(frame)
        return exceeded(entries[index])
    }

    /// The export read its last frame: open skips were held to their instruction's end. Returns (and records) the
    /// error to fail the export with when that makes more than `tolerance` frames.
    public func finish() -> RenderFrameError? {
        lock.lock()
        var closed: Entry?
        for index in open.sorted() {
            let start = entries[index].start, end = max(start + 1, entries[index].limit)
            entries[index].end = end
            missing.insert(integersIn: start..<end)
            closed = entries[index]
        }
        open.removeAll()
        let error = closed.flatMap(exceeded)
        lock.unlock()
        if let error { record(error) }
        return error
    }

    /// The export repeated the layer on `track`'s last picture over `frames` although its source has new frames there
    /// (a decode that stopped answering, #733): they count as drawn without the layer. Returns (and records) the error
    /// to fail the export with when that makes more than `tolerance` frames.
    public func held(_ frames: Range<Int>, track: Int32, source: LayerSource?) -> RenderFrameError? {
        guard !frames.isEmpty else { return nil }
        lock.lock()
        let entry = Entry(
            track: track, start: frames.lowerBound, end: frames.upperBound, limit: frames.upperBound, source: source,
            held: true)
        entries.append(entry)
        missing.insert(integersIn: frames)
        let error = exceeded(entry)
        lock.unlock()
        if let error { record(error) }
        return error
    }

    /// The failure once more than `tolerance` frames are missing, naming `entry`'s item and where skipping began.
    /// Called with the lock held.
    private func exceeded(_ entry: Entry) -> RenderFrameError? {
        let count = missing.count
        guard count > tolerance else { return nil }
        return RenderFrameError(
            frame: entry.start,
            reason: "source frame missing (\(count) frame\(count == 1 ? "" : "s") already drawn without a layer, "
                + "first at frame \(missing.first ?? entry.start); an export allows \(tolerance))",
            source: entry.source)
    }

    /// Timeline frames drawn without at least one of their layers (lanes missing on the same frame count once).
    public var skippedCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return missing.count
    }

    /// Each lane drawn without its picture, by span, in the order met; a lane's consecutive frames are one entry. Not
    /// capped: an export stops past `tolerance` frames, so it keeps at most that many entries per lane, and a preview
    /// keeps one per missing (frame, lane) it was asked for.
    public var skipped: [SkippedLayer] {
        lock.lock()
        defer { lock.unlock() }
        return entries.map(\.layer)
    }

    /// The layers drawn without their picture at timeline `frame`.
    public func skips(at frame: Int) -> [SkippedLayer] {
        skipped.filter { $0.start <= frame && frame < $0.end }
    }

    /// One line per skipped lane and span, for an export's warnings.
    public var warnings: [String] { skipped.map(\.description) }

    public var first: RenderFrameError? {
        lock.lock()
        defer { lock.unlock() }
        return recorded.first
    }

    public var all: [RenderFrameError] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }
}
