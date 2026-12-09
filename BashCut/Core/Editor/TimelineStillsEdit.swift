import BashCutAutomation
import BashCutEngine
import BashCutProject
import CryptoKit
import Foundation

/// The project-only parts of `review.window`, `timeline.sheet`, `ui.frames` and `review.layout` contrast: which
/// frames a sheet or grid shows, what each cell shows, the outputs a sheet draws, the cache key of a sheet, the
/// boxes and outlines of text items and the level per frame. Nothing here renders, reads files or edits; the document
/// draws the pictures and writes them.
public enum TimelineStillsEdit {
    /// The start of every clip on Main after the first: the cuts.
    public static func mainCuts(_ project: Project) -> [Int] {
        (project.tracks.first { $0.role == TrackRole.main }?.items.sorted { $0.at < $1.at } ?? []).dropFirst().map(\.at)
    }

    /// The frames a sheet shows: listed frames and `first`/`last`, every cut, the middle of each title, and a frame
    /// every `every` seconds (2 by default when nothing else is asked); at most `maximum`.
    public static func sheetFrames(_ project: Project, _ arguments: CommandArguments, maximum: Int) throws -> [Int] {
        let duration = project.duration
        let fps = project.fps.value
        var frames: [Int] = []
        for part in (arguments.optionalString("at") ?? "").split(separator: ",") {
            let text = part.trimmingCharacters(in: .whitespaces)
            switch text {
            case "first": frames.append(0)
            case "last": frames.append(duration - 1)
            default:
                guard let frame = Int(text) else { throw RPCFailure(-32602, "at: frame numbers, first or last") }
                frames.append(frame)
            }
        }
        if arguments.bool("cuts") { frames += [0] + mainCuts(project) }
        if arguments.bool("text") {
            frames += project.tracks.filter { $0.kind == TrackKind.text && $0.role != TrackRole.captions }
                .flatMap(\.items).map { $0.at + $0.duration / 2 }
        }
        if let entries = arguments.optionalString("entries") { frames += try entryFrames(project, entries) }
        let every = arguments.optionalDouble("every") ?? (frames.isEmpty ? 2 : nil)
        if let every { frames += stride(from: 0.0, to: Double(duration) / fps, by: every).map { Int(($0 * fps).rounded()) } }
        let kept = Set(frames.filter { $0 >= 0 && $0 < duration }).sorted()
        guard kept.count <= maximum else {
            throw RPCFailure(-32602, "\(kept.count) cells asked; at most \(maximum)")
        }
        return kept
    }

    /// The middle of each picture or title item plan apply built for the listed entries: a look at only what a
    /// revision changed.
    public static func entryFrames(_ project: Project, _ entries: String) throws -> [Int] {
        let ids = Set(entries.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
        let matched = project.tracks.filter { $0.kind != TrackKind.audio }.flatMap(\.items)
            .filter { ids.contains($0.fields[PlanCut.tag]?.string ?? "") }
        guard !matched.isEmpty else { throw RPCFailure(-32602, "No built item has plan.cut entry \(entries)") }
        return matched.map { $0.at + $0.duration / 2 }
    }

    /// What a cell shows: the visual items at `frame` and the text on screen.
    public static func cellIndex(_ project: Project, frame: Int, cell: Int) -> [String: JSONValue] {
        var items: [JSONValue] = [], text: [JSONValue] = []
        for track in project.tracks where track.kind != TrackKind.audio {
            for item in track.items where item.at <= frame && frame < item.end {
                items.append(.string(item.id))
                if track.kind == TrackKind.text, !item.text.isEmpty { text.append(.string(item.text)) }
            }
        }
        return [
            "cell": .integer(cell), "frame": .integer(frame),
            "seconds": .number((Double(frame) / project.fps.value * 1_000).rounded() / 1_000), "items": .array(items),
            "text": .array(text),
        ]
    }

    /// `all`: every output preset of the project with a platform; or preset names, comma separated. Only platforms
    /// of the frame's shape, each once.
    public static func sheetPlatforms(_ project: Project, _ text: String?) throws -> [OutputPlatform] {
        guard let text, !text.isEmpty else { return [] }
        let names = text == "all" ? project.outputPresets : text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        var platforms: [OutputPlatform] = []
        for name in names {
            guard let preset = ExportPreset(rawValue: name) else { throw RPCFailure(-32602, "Unknown output \(name)") }
            if let platform = preset.platform, platform.vertical == (project.height > project.width),
                !platforms.contains(where: { $0.id == platform.id })
            {
                platforms.append(platform)
            }
        }
        return platforms
    }

    /// The cache folder name of a sheet: the same project revision and request give the same key.
    public static func sheetKey(
        _ project: Project, frames: [Int], size: Int, grid: (columns: Int?, rows: Int?), platforms: [OutputPlatform]
    ) -> String {
        let request = [
            project["id"]?.string ?? "", "\(project.revision)", "\(frames)", "\(size)", "\(grid.columns ?? 0)",
            "\(grid.rows ?? 0)", platforms.map(\.id).joined(separator: ","),
        ].joined(separator: "|")
        return SHA256.hash(data: Data(request.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    /// The columns of a sheet and the cells on each page: 8 × 3 for a portrait frame, 6 × 6 otherwise.
    public static func sheetLayout(_ project: Project, columns: Int?, rows: Int?) -> (columns: Int, perSheet: Int) {
        let portrait = project.height > project.width
        let columns = columns ?? (portrait ? 8 : 6)
        return (columns, columns * (rows ?? (portrait ? 3 : 6)))
    }

    /// The rows of `ui.frames`: the listed timeline frames, then the middle of each listed item; 1–40 in all.
    public static func compareRows(_ project: Project, _ arguments: CommandArguments) throws -> [(frame: Int, item: String?)] {
        var rows: [(frame: Int, item: String?)] = try (arguments.optionalString("frames") ?? "").split(separator: ",").map {
            guard let frame = Int($0.trimmingCharacters(in: .whitespaces)), frame >= 0, frame < project.duration else {
                throw RPCFailure(-32602, "frames must be timeline frames inside the edit")
            }
            return (frame, nil)
        }
        for id in (arguments.optionalString("items") ?? "").split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) {
            guard let item = project.tracks.flatMap(\.items).first(where: { $0.id == id }) else {
                throw RPCFailure(-32602, "Unknown item \(id)")
            }
            rows.append((item.at + item.duration / 2, id))
        }
        guard !rows.isEmpty, rows.count <= 40 else { throw RPCFailure(-32602, "Give 1–40 frames or items") }
        return rows
    }

    /// The review window around `center`: its first and last frame (`span` either side, inside the timeline) and
    /// the frames it shows, every `step`.
    public static func window(
        _ project: Project, center: Int, span: Int, step: Int
    ) throws -> (first: Int, last: Int, frames: [Int]) {
        guard center >= 0, center < project.duration else { throw RPCFailure(-32602, "frame must be within the timeline") }
        let first = max(0, center - span), last = min(project.duration - 1, center + span)
        return (first, last, Array(stride(from: first, through: last, by: step)))
    }

    /// The level per frame from 10 ms windows starting at frame `first`: the mean power of each frame's windows in
    /// dB to 0.1, or null where no window falls.
    public static func frameLevels(_ frames: [Int], first: Int, fps: Double, levels: [Float]?) -> [JSONValue] {
        frames.map { frame in
            let start = Int((Double(frame - first) / fps * 100).rounded(.down))
            let end = max(start + 1, Int((Double(frame - first + 1) / fps * 100).rounded(.down)))
            let slice = (levels ?? []).dropFirst(start).prefix(end - start)
            guard !slice.isEmpty else { return .object(["frame": .integer(frame), "db": .null]) }
            let power = slice.reduce(0) { $0 + pow(10, Double($1) / 10) } / Double(slice.count)
            return .object(["frame": .integer(frame), "db": .number((10 * log10(max(power, 1e-10)) * 10).rounded() / 10)])
        }
    }

    /// Whether text item `id` has an outline (`textStyle.strokeWidth` over 0).
    public static func outlined(_ project: Project, _ id: String?) -> Bool {
        guard let id, let item = project.tracks.flatMap(\.items).first(where: { $0.id == id }) else { return false }
        return (item["textStyle"]?.object["strokeWidth"]?.double ?? 0) > 0
    }

    /// Whether text item `id` stands on its own box (`textStyle.background` at opacity 0.5 or more).
    public static func plated(_ project: Project, _ id: String?) -> Bool {
        guard let id, let item = project.tracks.flatMap(\.items).first(where: { $0.id == id }),
            let box = item["textStyle"]?.object["background"]?.object
        else { return false }
        return (box["opacity"]?.double ?? 1) >= 0.5
    }

    /// The colours of text item `id` and the box it stands on (`textStyle.background` at opacity 0.5 or more): its
    /// fill (and the word-state fills when it shows words as spoken), the box colour and opacity (B7).
    public static func plate(_ project: Project, _ id: String?) -> (fills: [String], color: String, opacity: Double)? {
        guard plated(project, id), let id, let item = project.tracks.flatMap(\.items).first(where: { $0.id == id }) else {
            return nil
        }
        let style = item["textStyle"]?.object ?? [:]
        let box = style["background"]?.object ?? [:]
        var fills = [style["fill"]?.string ?? TextPresetStyle.fill(item.textPreset)]
        fills += (item.wordStates ?? [:]).sorted { $0.key < $1.key }.compactMap { $0.value["fill"]?.string }
        return (fills, box["color"]?.string ?? "#000000", box["opacity"]?.double ?? 1)
    }
}
