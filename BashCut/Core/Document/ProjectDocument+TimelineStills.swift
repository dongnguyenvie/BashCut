@preconcurrency import AVFoundation
import BashCutAutomation
import BashCutEditor
import BashCutEngine
import BashCutProject
import Foundation

/// The composed timeline as pictures, without exporting: `review.window` (P0-B3) shows what happens across a cut,
/// frame by frame with the sound level and the words, and `timeline.sheet` (P0-B4) lays the edit out on contact
/// sheets with an index of what each cell shows, optionally once per output with its covered zones.
extension ProjectDocument {
    func registerTimelineStillsCommands() {
        handle("review.window") { document, arguments, _ in try await document.reviewWindow(arguments) }
        handle("timeline.sheet") { document, arguments, _ in try await document.timelineSheet(arguments) }
        handle("ui.frames") { document, arguments, _ in try await document.compareFrames(arguments) }
        handle("review.layout") { document, arguments, _ in
            let frame = arguments.optionalInt("frame")
            let words = await document.syncWords()
            var result = ReviewLayout.json(
                document.project, context: document.reviewContext(), frame: frame, range: try arguments.frameRange(),
                words: words.source == "none" ? nil : words.words
            ).object
            if arguments.bool("ink") { result["ink"] = try await document.frameInk(frame ?? 0) }
            if arguments.bool("contrast"), case .array(let items)? = result["items"] {
                result["items"] = .array(try await document.measureContrast(items, frame: frame))
            }
            return .object(result)
        }
    }

    /// `frame` as composed: its mean luma (0–100) and the share of pixels that text and overlay layers change
    /// (ink), against the same frame with only Main.
    func frameInk(_ frame: Int) async throws -> JSONValue {
        guard let root = fileURL?.deletingLastPathComponent(), frame < project.duration else { return .null }
        var bare = project
        for index in bare.tracks.indices where bare.tracks[index].kind == TrackKind.text
            || (bare.tracks[index].kind == TrackKind.video && bare.tracks[index].role != TrackRole.main)
        {
            bare.tracks[index]["hidden"] = .bool(true)
        }
        bare.revision = 0
        let plain = try await engine.build(bare, root: root, workspace: settings.workspace, purpose: .preview)
        guard let composed = try await timelineImages([frame], maximumSide: 480)[0],
            let main = try await images(of: plain, frames: [frame], maximumSide: 480)[0]
        else { return .null }
        let ink = MediaStills.contrast(withText: composed, without: main, rect: CGRect(x: 0, y: 0, width: 1, height: 1))
        let stats = ColorMeasure.stats(composed)
        return .object([
            "frame": .integer(frame), "luma": .number((stats.mean * 10).rounded() / 10), "mid": .number((stats.mid * 10).rounded() / 10),
            "inkShare": .number(((Double(ink?.pixels ?? 0) / Double(composed.width * composed.height)) * 1_000).rounded() / 1_000),
        ])
    }

    /// Each text row with `contrast` measured on the composed frame (at `frame`, or the item's middle) against the
    /// same frame with every text layer hidden.
    func measureContrast(_ rows: [JSONValue], frame: Int?) async throws -> [JSONValue] {
        guard let root = fileURL?.deletingLastPathComponent() else { throw RPCFailure(-32602, "Open a saved project first") }
        var bare = project
        for index in bare.tracks.indices where bare.tracks[index].kind == TrackKind.text {
            bare.tracks[index]["hidden"] = .bool(true)
        }
        bare.revision = 0
        let textless = try await engine.build(bare, root: root, workspace: settings.workspace, purpose: .preview)
        let side = 720
        let frames = rows.map { row -> Int in
            frame ?? ((row.object["at"]?.int ?? 0) + (row.object["end"]?.int ?? 0)) / 2
        }
        let with = try await timelineImages(frames, maximumSide: side)
        let without = try await images(of: textless, frames: frames, maximumSide: side)
        let width = Double(project.width), height = Double(project.height)
        return zip(rows, frames).map { row, at in
            var fields = row.object
            let bounds = fields["bounds"]?.object ?? [:]
            let rect = CGRect(
                x: (bounds["x"]?.double ?? 0) / width, y: (bounds["y"]?.double ?? 0) / height,
                width: (bounds["width"]?.double ?? 0) / width, height: (bounds["height"]?.double ?? 0) / height)
            let id = fields["id"]?.string
            let ownPlate = TimelineStillsEdit.plate(project, id)
            if let first = with[at], let second = without[at],
                let measured = ownPlate.flatMap({
                    MediaStills.plateContrast(fills: $0.fills, plate: $0.color, opacity: $0.opacity, without: second, rect: rect)
                }) ?? MediaStills.contrast(
                    withText: first, without: second, rect: rect, plate: TimelineStillsEdit.plated(project, id),
                    outlined: TimelineStillsEdit.outlined(project, id))
            {
                fields["contrast"] = .object([
                    "ratio": .number((measured.ratio * 100).rounded() / 100), "frame": .integer(at),
                    "meanRatio": .number((measured.meanRatio * 100).rounded() / 100),
                    "basis": .string(
                        ownPlate != nil ? "ownPlate" : TimelineStillsEdit.plated(project, id) ? "plate"
                            : TimelineStillsEdit.outlined(project, id) ? "outline" : "mean"),
                    "textLuminance": .number((measured.text * 1_000).rounded() / 1_000),
                    "backgroundLuminance": .number((measured.background * 1_000).rounded() / 1_000),
                    "textPixels": .integer(measured.pixels),
                    "lightRatio": .number((measured.lightRatio * 100).rounded() / 100),
                    "darkRatio": .number((measured.darkRatio * 100).rounded() / 100),
                ])
            } else {
                fields["contrast"] = .null
            }
            return .object(fields)
        }
    }

    /// Before and after in one grid (P0-B5): the frame without colour or the source frame, next to the edit.
    func compareFrames(_ arguments: CommandArguments) async throws -> JSONValue {
        let mode = try arguments.string("compare")
        let rows = try TimelineStillsEdit.compareRows(project, arguments)
        return try await frameGrid(rows, mode: mode, width: arguments.optionalInt("width") ?? 390)
    }

    /// The grid of `compareFrames`: each row's frame without colour (graded) or its source frame (source: of the
    /// clip on Main, or of `sourceItem`), next to the edit.
    func frameGrid(
        _ rows: [(frame: Int, item: String?)], mode: String, width: Int, sourceItem: String? = nil
    ) async throws -> JSONValue {
        let longEdge = Int((Double(width) * Double(max(project.width, project.height)) / Double(max(1, project.width))).rounded())
        let drawn = try await timelineFrames(rows.map(\.frame), maximumSide: longEdge)
        let edited = drawn.images
        var warnings = drawn.warnings
        var before: [Int: CGImage] = [:]
        var sources: [Int: Double] = [:]
        if mode == "graded" {
            guard let root = fileURL?.deletingLastPathComponent() else { throw RPCFailure(-32602, "Open a saved project first") }
            var ungraded = project.withoutColorEffects()
            ungraded.revision = 0
            let snapshot = try await engine.build(ungraded, root: root, workspace: settings.workspace, purpose: .preview)
            let plain = try await drawnFrames(of: snapshot, frames: rows.map(\.frame), maximumSide: longEdge)
            before = plain.images
            warnings = Array(Set(warnings + plain.warnings)).sorted()
        } else {
            (before, sources) = try await sourceFrames(rows.map(\.frame), maximumSide: longEdge, item: sourceItem)
        }
        let fps = project.fps.value
        let cells = rows.flatMap { row in
            [
                MediaStills.Cell(image: before[row.frame], label: "f\(row.frame) \(mode == "graded" ? "ungraded" : "source")", group: 0),
                MediaStills.Cell(image: edited[row.frame], label: "f\(row.frame) \(MediaStills.clock(Double(row.frame) / fps)) edit", group: 1),
            ]
        }
        guard let image = MediaStills.sheet(cells, columns: 2, longEdge: longEdge) else {
            throw RPCFailure(-32603, "The grid is too large; lower width")
        }
        let directory = try stillsDirectory()
        let url = directory.appendingPathComponent("compare-\(mode)-r\(project.revision)-\(Int(Date().timeIntervalSince1970)).png")
        try MediaStills.png(image).write(to: url, options: .atomic)
        MediaStills.prune(directory, keeping: Self.keptStills)
        var result: [String: JSONValue] = [
            "path": .string(url.path), "columns": .array([.string(mode == "graded" ? "ungraded" : "source"), .string("edit")]),
            "rows": .array(rows.map { row in
                var json: [String: JSONValue] = ["frame": .integer(row.frame)]
                if let item = row.item { json["item"] = .string(item) }
                if let seconds = sources[row.frame] { json["sourceSeconds"] = .number((seconds * 1_000).rounded() / 1_000) }
                return .object(json)
            }),
            "width": .integer(image.width), "height": .integer(image.height),
        ]
        if !warnings.isEmpty { result["warnings"] = .array(warnings.map(JSONValue.string)) }
        return .object(result)
    }

    /// The source frame the clip on Main (or `item`) shows at each timeline frame (no reframe, no grade), and its
    /// source second.
    private func sourceFrames(_ frames: [Int], maximumSide: Int, item: String? = nil) async throws -> ([Int: CGImage], [Int: Double]) {
        let main = item.map { id in project.tracks.flatMap(\.items).filter { $0.id == id } }
            ?? project.tracks.first { $0.role == TrackRole.main }?.items ?? []
        var images: [Int: CGImage] = [:], seconds: [Int: Double] = [:]
        for frame in frames {
            guard let clip = main.first(where: { $0.at <= frame && frame < $0.end }), let mediaID = clip.mediaID,
                let media = project.media.first(where: { $0.id == mediaID }), let url = try? analysisSource(mediaID).url
            else { continue }
            let second = Double(clip.sourceIn) / media.fps.value
                + clip.sourceSeconds(afterFrames: frame - clip.at, fps: project.fps)
            seconds[frame] = second
            let index = min(max(0, media.frames - 1), Int((second * media.fps.value).rounded(.down)))
            images[frame] = try await MediaStills.images(
                url: url, isImage: media.isImage, fps: media.fps, frames: [index], maximumSide: maximumSide)[index]
        }
        return (images, seconds)
    }

    /// The preview composition of this revision, waiting up to 5 s for it after an edit.
    func currentComposition() async throws -> CompositionSnapshot {
        for _ in 0..<500 where preview.currentBuild == nil && project.duration > 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard project.duration > 0, let snapshot = preview.currentBuild else {
            throw RPCFailure(-32602, "The timeline has no picture yet")
        }
        return snapshot
    }

    /// Composed frames of the timeline, each fitted inside `maximumSide` pixels.
    func timelineImages(_ frames: [Int], maximumSide: Int) async throws -> [Int: CGImage] {
        try await timelineFrames(frames, maximumSide: maximumSide).images
    }

    /// Like `timelineImages`, with the layers drawn without their picture (`warnings`, as `ui frame` words them).
    func timelineFrames(_ frames: [Int], maximumSide: Int) async throws -> DrawnFrames {
        try await drawnFrames(of: try await currentComposition(), frames: frames, maximumSide: maximumSide)
    }

    func images(of snapshot: CompositionSnapshot, frames: [Int], maximumSide: Int) async throws -> [Int: CGImage] {
        try await drawnFrames(of: snapshot, frames: frames, maximumSide: maximumSide).images
    }

    func drawnFrames(of snapshot: CompositionSnapshot, frames: [Int], maximumSide: Int) async throws -> DrawnFrames {
        // Like ui.frame: video this Mac cannot decode (AV1, VP9) is an error, never handed to the image generator,
        // whose asset reader raises an Objective-C exception on it and takes the app down.
        var undecodable: [UndecodableMedia] = []
        for frame in frames {
            for media in snapshot.undecodable(at: frame) where !undecodable.contains(media) { undecodable.append(media) }
        }
        if !undecodable.isEmpty { throw UndecodableMediaError(undecodable) }
        let generator = AVAssetImageGenerator(asset: snapshot.composition)
        generator.videoComposition = snapshot.videoComposition
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maximumSide, height: maximumSide)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        var result: [Int: CGImage] = [:]
        for await image in generator.images(for: frames.map(project.fps.time)) {
            try Task.checkCancellation()
            if let picture = try? image.image { result[project.fps.frame(image.requestedTime)] = picture }
        }
        return DrawnFrames(images: result, warnings: snapshot.layerWarnings(at: frames))
    }

    func reviewWindow(_ arguments: CommandArguments) async throws -> JSONValue {
        let center = try arguments.int("frame")
        let span = arguments.optionalInt("span") ?? 6, step = arguments.optionalInt("step") ?? 1
        let (first, last, frames) = try TimelineStillsEdit.window(project, center: center, span: span, step: step)
        let width = arguments.optionalInt("width") ?? 1_600
        let fps = project.fps.value
        let images = try await timelineImages(frames, maximumSide: max(120, width / max(1, frames.count) * 2))
        let snapshot = try await currentComposition()
        let from = Double(first) / fps, to = Double(last + 1) / fps
        let range = CMTimeRange(start: project.fps.time(first), end: project.fps.time(last + 1))
        let levels = try await RenderDrift.envelope(snapshot.composition, mix: snapshot.audioMix, range: range)
        let words = await syncWords().words.filter { $0.end > first && $0.at <= last }
        let cuts = TimelineStillsEdit.mainCuts(project).filter { $0 >= first && $0 <= last }
        let strip = MediaStills.Strip(
            frames: frames.map { (Double($0) / fps, images[$0]) },
            levels: levels.map { (0.01, $0.map(Double.init)) },
            gaps: [], words: words.map { ($0.text, Double($0.at) / fps, Double($0.end) / fps) }, from: from, to: to,
            levelsFrom: from, marks: cuts.map { Double($0) / fps }, labels: frames.map { "f\($0)" })
        guard let image = MediaStills.strip(strip, width: width) else {
            throw RPCFailure(-32603, "The window could not be drawn; lower width")
        }
        let directory = try stillsDirectory()
        let url = directory.appendingPathComponent("window-r\(project.revision)-f\(center)-\(span)-\(width).png")
        try MediaStills.png(image).write(to: url, options: .atomic)
        MediaStills.prune(directory, keeping: Self.keptStills)
        // The level per frame: mean power of its 10 ms windows.
        let perFrame = TimelineStillsEdit.frameLevels(frames, first: first, fps: fps, levels: levels)
        var result: [String: JSONValue] = [
            "path": .string(url.path), "revision": .integer(project.revision), "frame": .integer(center),
            "frames": .array(frames.map { .object(["frame": .integer($0), "seconds": .number((Double($0) / fps * 1_000).rounded() / 1_000)]) }),
            "cuts": .array(cuts.map(JSONValue.integer)),
            "words": .array(words.map { .object(["text": .string($0.text), "at": .integer($0.at), "end": .integer($0.end)]) }),
            "levels": levels == nil ? .null : .array(perFrame), "width": .integer(image.width),
            "height": .integer(image.height),
        ]
        // Layers the strip shows without their picture (their source has no frame there).
        let skipped = snapshot.layerWarnings(at: frames)
        if !skipped.isEmpty { result["warnings"] = .array(skipped.map(JSONValue.string)) }
        return .object(result)
    }

    func timelineSheet(_ arguments: CommandArguments) async throws -> JSONValue {
        guard let root = fileURL?.deletingLastPathComponent() else { throw RPCFailure(-32602, "Open a saved project first") }
        let frames = try TimelineStillsEdit.sheetFrames(project, arguments, maximum: Self.maximumStills)
        guard !frames.isEmpty else { throw RPCFailure(-32602, "The timeline is empty") }
        let size = arguments.optionalInt("size") ?? 320
        let platforms = try TimelineStillsEdit.sheetPlatforms(project, arguments.optionalString("outputs"))
        let columnsAsked = arguments.optionalInt("columns"), rowsAsked = arguments.optionalInt("rows")
        // Kept per revision and request: asking again reads the index.
        let key = TimelineStillsEdit.sheetKey(
            project, frames: frames, size: size, grid: (columnsAsked, rowsAsked), platforms: platforms)
        let folder = ProjectCache.url(.timelineSheets, projectRoot: root).appendingPathComponent(key, isDirectory: true)
        let index = folder.appendingPathComponent("index.json")
        if let data = try? Data(contentsOf: index), case .object(var cached)? = try? JSONValue(parsing: data) {
            cached["cached"] = .bool(true)
            return .object(cached)
        }
        let drawn = try await timelineFrames(frames, maximumSide: size)
        let images = drawn.images
        let (columns, perSheet) = TimelineStillsEdit.sheetLayout(project, columns: columnsAsked, rows: rowsAsked)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var sheets: [JSONValue] = []
        for (group, platform) in ([nil] + platforms.map(Optional.some)).enumerated() {
            let cells = frames.enumerated().map { number, frame in
                MediaStills.Cell(
                    image: images[frame],
                    label: [platform?.id, "\(number + 1)", MediaStills.clock(Double(frame) / project.fps.value)]
                        .compactMap { $0 }.joined(separator: " "),
                    group: group, zones: platform?.safeArea)
            }
            for (page, start) in stride(from: 0, to: cells.count, by: perSheet).enumerated() {
                let part = Array(cells[start..<min(cells.count, start + perSheet)])
                guard let image = MediaStills.sheet(part, columns: columns, longEdge: size) else {
                    throw RPCFailure(-32603, "The sheet is too large; lower size or columns")
                }
                let url = folder.appendingPathComponent("\(platform?.id ?? "sheet")-\(page + 1).png")
                try MediaStills.png(image).write(to: url, options: .atomic)
                sheets.append(.object([
                    "path": .string(url.path), "output": platform.map { .string($0.id) } ?? .null,
                    "firstCell": .integer(start + 1), "cells": .integer(part.count), "width": .integer(image.width),
                    "height": .integer(image.height),
                ]))
            }
        }
        var result: [String: JSONValue] = [
            "revision": .integer(project.revision), "index": .string(index.path), "sheets": .array(sheets),
            "cells": .array(frames.enumerated().map { .object(TimelineStillsEdit.cellIndex(project, frame: $1, cell: $0 + 1)) }),
            "columns": .integer(columns), "cached": .bool(false),
        ]
        // Layers the sheets show without their picture; kept in the index, so a cached read repeats them.
        if !drawn.warnings.isEmpty { result["warnings"] = .array(drawn.warnings.map(JSONValue.string)) }
        try JSONEncoder().encode(JSONValue.object(result)).write(to: index, options: .atomic)
        Self.pruneSheets(ProjectCache.url(.timelineSheets, projectRoot: root), keeping: 20)
        return .object(result)
    }

    /// Keeps the `limit` newest sheet folders.
    private static func pruneSheets(_ directory: URL, keeping limit: Int) {
        guard let folders = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles])
        else { return }
        let modified = { (url: URL) in
            (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
        }
        for url in folders.sorted(by: { modified($0) > modified($1) }).dropFirst(limit) {
            try? FileManager.default.removeItem(at: url)
        }
    }
}

/// Composed frames of the timeline and the layers drawn without their picture in them.
struct DrawnFrames {
    var images: [Int: CGImage]
    var warnings: [String]
}
