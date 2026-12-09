@preconcurrency import AVFoundation
import BashCutProject
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Source frames as pictures for agents (P0-A5): exact frames of any media by source time, contact sheets with a
/// label per cell, and a filmstrip with the sound level, the gaps and the words under it. They read the file
/// itself, never the timeline, so footage can be looked at before it is placed.
public enum MediaStills {
    /// Exact source frames of a file, each fitted inside `maximumSide` pixels (nil keeps the source size). A still
    /// image is its own frame 0. Frames that cannot be decoded are left out.
    public static func images(
        url: URL, isImage: Bool, fps: FrameRate, frames: [Int], maximumSide: Int?
    ) async throws -> [Int: CGImage] {
        guard !frames.isEmpty else { return [:] }
        if isImage {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
            else { throw ProjectError.invalid("The image \(url.lastPathComponent) cannot be read") }
            let fitted = maximumSide.map { fit(image, maximumSide: $0) } ?? image
            return Dictionary(uniqueKeysWithValues: frames.map { ($0, fitted) })
        }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        if let maximumSide { generator.maximumSize = CGSize(width: maximumSide, height: maximumSide) }
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        var result: [Int: CGImage] = [:]
        for await image in generator.images(for: frames.map(fps.time)) {
            try Task.checkCancellation()
            if let picture = try? image.image { result[fps.frame(image.requestedTime)] = picture }
        }
        return result
    }

    /// A video file's length in seconds and frame rate (its nominal rate, 30 when it has none), for files outside
    /// the project (`media frames --file`); nil without a video track or a length.
    @concurrent public static func videoTiming(_ url: URL) async throws -> (seconds: Double, fps: FrameRate)? {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { return nil }
        let seconds = try await asset.load(.duration).seconds
        let rate = Double(try await track.load(.nominalFrameRate))
        guard seconds.isFinite, seconds > 0 else { return nil }
        return (seconds, FrameRate(Int(((rate > 0 ? rate : 30) * 1_000).rounded()), 1_000))
    }

    /// How many frames `seconds` of video at `fps` hold: rounded to the nearest frame (never truncated, which would
    /// drop the last frame of a length like 59.94 frames), at least one.
    public static func frameCount(seconds: Double, fps: FrameRate) -> Int {
        max(1, Int((seconds * fps.value).rounded()))
    }

    /// `image` scaled down to fit inside `maximumSide` pixels; a smaller image is returned as is.
    public static func fit(_ image: CGImage, maximumSide: Int) -> CGImage {
        let largest = max(image.width, image.height)
        guard largest > maximumSide else { return image }
        let scale = Double(maximumSide) / Double(largest)
        let size = CGSize(width: max(1, (Double(image.width) * scale).rounded()),
                          height: max(1, (Double(image.height) * scale).rounded()))
        guard let context = canvas(Int(size.width), Int(size.height), flipped: false) else { return image }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(origin: .zero, size: size))
        return context.makeImage() ?? image
    }

    /// Sound levels of a whole file measured like `media.analyze`, for media without a stored record.
    @concurrent public static func levels(url: URL) async throws -> MediaAnalysis.Sound? {
        try await MediaAnalyzer.sound(AVURLAsset(url: url))
    }

    /// Contrast of text against what is behind it, measured: inside `rect` (fractions of the frame from the top-left),
    /// the pixels that differ between the frame with text and without it are the text; their WCAG relative luminance
    /// in the frame with text against the same pixels without it gives the ratio (1–21). Text on its own plate
    /// (`plate`: a background box) changes the whole box, so the changed pixels split at the middle of their
    /// luminance: the larger part is the plate, which is what the letters stand on. Outlined text (`outlined`: a
    /// stroke) reads by whichever of its parts stands apart from the picture, so its ratio is the higher of the light
    /// and dark parts' (#507-17). Nil when no pixel changed.
    public struct Contrast: Sendable, Equatable {
        /// The text against what was behind it: the mean text luminance, or for outlined text its stronger part.
        public let ratio: Double
        /// Mean text luminance against the mean of what was behind it.
        public let meanRatio: Double
        public let text: Double
        public let background: Double
        public let pixels: Int
        /// The light and dark parts of the text (90th and 10th percentile luminance, such as a fill and its outline)
        /// against the background.
        public let lightRatio: Double
        public let darkRatio: Double
    }

    public static func contrast(
        withText: CGImage, without: CGImage, rect: CGRect, plate: Bool = false, outlined: Bool = false
    ) -> Contrast? {
        let width = withText.width, height = withText.height
        guard let first = pixels(withText, width: width, height: height),
            let second = pixels(without, width: width, height: height)
        else { return nil }
        let x0 = max(0, Int(rect.minX * Double(width))), x1 = min(width, Int(rect.maxX * Double(width)))
        let y0 = max(0, Int(rect.minY * Double(height))), y1 = min(height, Int(rect.maxY * Double(height)))
        var text: [Double] = [], background = 0.0
        for y in y0..<max(y0, y1) {
            for x in x0..<max(x0, x1) {
                let offset = (y * width + x) * 4
                let change = (0..<3).map { abs(Int(first[offset + $0]) - Int(second[offset + $0])) }.max() ?? 0
                guard change > 24 else { continue }
                text.append(luminance(first, offset))
                background += luminance(second, offset)
            }
        }
        guard !text.isEmpty else { return nil }
        var behind = background / Double(text.count)
        if plate, let lowest = text.min(), let highest = text.max() {
            let middle = (lowest + highest) / 2
            let dark = text.filter { $0 < middle }, light = text.filter { $0 >= middle }
            if !dark.isEmpty, !light.isEmpty {
                let (box, letters) = dark.count >= light.count ? (dark, light) : (light, dark)
                behind = box.reduce(0, +) / Double(box.count)
                text = letters
            }
        }
        let ratio = { (value: Double) in (max(value, behind) + 0.05) / (min(value, behind) + 0.05) }
        let sorted = text.sorted()
        let mean = text.reduce(0, +) / Double(text.count)
        let light = ratio(sorted[Int(Double(sorted.count - 1) * 0.9)])
        let dark = ratio(sorted[Int(Double(sorted.count - 1) * 0.1)])
        return Contrast(
            ratio: outlined ? max(light, dark, ratio(mean)) : ratio(mean), meanRatio: ratio(mean), text: mean,
            background: behind, pixels: text.count, lightRatio: light, darkRatio: dark)
    }

    /// RGBA bytes of `image` drawn at `width × height`, top row first.
    static func pixels(_ image: CGImage, width: Int, height: Int) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(
                data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? bytes : nil
    }

    static func luminance(_ bytes: [UInt8], _ offset: Int) -> Double {
        let linear = { (value: UInt8) -> Double in
            let channel = Double(value) / 255
            return channel <= 0.040_45 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(bytes[offset]) + 0.7152 * linear(bytes[offset + 1]) + 0.0722 * linear(bytes[offset + 2])
    }

    /// Removes all but the `limit` newest PNGs in `directory`.
    public static func prune(_ directory: URL, keeping limit: Int) {
        guard let values = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles])
        else { return }
        let modified = { (url: URL) in
            (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
        }
        let sorted = values.filter { $0.pathExtension == "png" }.sorted { modified($0) > modified($1) }
        for url in sorted.dropFirst(limit) { try? FileManager.default.removeItem(at: url) }
    }

    public static func png(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw ProjectError.invalid("The picture could not be encoded")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw ProjectError.invalid("The picture could not be encoded") }
        return data as Data
    }

    // MARK: Contact sheet

    public struct Cell: Sendable {
        public let image: CGImage?
        public let label: String
        /// Cells of one media share a label colour; the colour changes with the group.
        public let group: Int
        /// A platform's zones its interface covers, drawn over the picture.
        public let zones: SafeArea?

        public init(image: CGImage?, label: String, group: Int, zones: SafeArea? = nil) {
            self.image = image
            self.label = label
            self.group = group
            self.zones = zones
        }
    }

    /// A grid of `cells`, `columns` wide, each cell `longEdge` pixels on its long side at the most common picture
    /// shape, pictures fitted inside on black with their label in the bottom-left corner.
    public static func sheet(_ cells: [Cell], columns: Int, longEdge: Int) -> CGImage? {
        let aspects = cells.compactMap(\.image).map { Double($0.width) / Double(max(1, $0.height)) }.sorted()
        let aspect = aspects.isEmpty ? 16.0 / 9 : aspects[aspects.count / 2]
        let cellWidth = aspect >= 1 ? longEdge : max(16, Int((Double(longEdge) * aspect).rounded()))
        let cellHeight = aspect >= 1 ? max(16, Int((Double(longEdge) / aspect).rounded())) : longEdge
        let columns = max(1, min(columns, cells.count))
        let rows = (cells.count + columns - 1) / columns
        let gap = 4
        let width = columns * cellWidth + (columns + 1) * gap
        let height = rows * cellHeight + (rows + 1) * gap
        guard let context = canvas(width, height) else { return nil }
        fill(context, CGRect(x: 0, y: 0, width: width, height: height), grey: 0.12)
        for (index, cell) in cells.enumerated() {
            let rect = CGRect(
                x: gap + (index % columns) * (cellWidth + gap), y: gap + (index / columns) * (cellHeight + gap),
                width: cellWidth, height: cellHeight)
            fill(context, rect, grey: 0)
            if let image = cell.image {
                let picture = draw(image, fittedIn: rect, context: context)
                if let zones = cell.zones { drawZones(zones, over: picture, context: context) }
            }
            let colour: CGColor = cell.group.isMultiple(of: 2)
                ? CGColor(red: 1, green: 0.85, blue: 0.2, alpha: 1) : CGColor(red: 0.3, green: 0.9, blue: 1, alpha: 1)
            label(cell.label, at: CGPoint(x: rect.minX + 4, y: rect.maxY - 4),
                  Style(size: max(11, Double(cellWidth) / 14), colour: colour, anchor: .bottom), context: context)
        }
        return context.makeImage()
    }

    // MARK: Filmstrip

    public struct Strip: Sendable {
        public var frames: [(seconds: Double, image: CGImage?)]
        /// Sound level in dBFS per window, starting at source second 0.
        public var levels: (window: Double, values: [Double])?
        public var gaps: [(start: Double, end: Double)]
        public var words: [(text: String, start: Double, end: Double)]
        public var from: Double
        public var to: Double
        /// Second of the first level window (0 for a whole file).
        public var levelsFrom: Double
        /// Seconds drawn as vertical lines across the strip (cuts).
        public var marks: [Double]
        /// Labels for the frames in place of their time (timeline frame numbers).
        public var labels: [String]

        public init(
            frames: [(seconds: Double, image: CGImage?)], levels: (window: Double, values: [Double])?,
            gaps: [(start: Double, end: Double)], words: [(text: String, start: Double, end: Double)], from: Double,
            to: Double, levelsFrom: Double = 0, marks: [Double] = [], labels: [String] = []
        ) {
            self.frames = frames
            self.levels = levels
            self.gaps = gaps
            self.words = words
            self.from = from
            self.to = to
            self.levelsFrom = levelsFrom
            self.marks = marks
            self.labels = labels
        }
    }

    /// Frames along the top (none for sound alone), then a time ruler, the sound level (−60…0 dBFS) with the gaps shaded, and the words at
    /// their times on two alternating lines.
    public static func strip(_ strip: Strip, width: Int) -> CGImage? {
        let count = max(1, strip.frames.count)
        let aspects = strip.frames.compactMap(\.image).map { Double($0.width) / Double(max(1, $0.height)) }.sorted()
        let aspect = aspects.isEmpty ? 16.0 / 9 : aspects[aspects.count / 2]
        let cellWidth = Double(width) / Double(count)
        // Sound alone has no frame row.
        let picture = strip.frames.isEmpty ? 0 : max(24, (cellWidth / aspect).rounded())
        let ruler = 22.0, wave = 110.0, text = 44.0
        let height = Int(picture + ruler + wave + text)
        guard let context = canvas(width, height), strip.to > strip.from else { return nil }
        let span = strip.to - strip.from
        let x = { (seconds: Double) in (seconds - strip.from) / span * Double(width) }
        fill(context, CGRect(x: 0, y: 0, width: width, height: height), grey: 0.1)
        for (index, frame) in strip.frames.enumerated() {
            let rect = CGRect(x: Double(index) * cellWidth, y: 0, width: cellWidth - 2, height: picture)
            fill(context, rect, grey: 0)
            if let image = frame.image { draw(image, fittedIn: rect, context: context) }
            let text = strip.labels.indices.contains(index) ? strip.labels[index] : clock(frame.seconds)
            label(text, at: CGPoint(x: rect.minX + 3, y: rect.maxY - 3), Style(size: 11, anchor: .bottom), context: context)
        }
        let waveTop = picture + ruler
        for gap in strip.gaps where gap.end > strip.from && gap.start < strip.to {
            let rect = CGRect(x: x(max(gap.start, strip.from)), y: waveTop,
                              width: x(min(gap.end, strip.to)) - x(max(gap.start, strip.from)), height: wave + text)
            context.setFillColor(CGColor(red: 0.25, green: 0.45, blue: 1, alpha: 0.28))
            context.fill(rect)
        }
        drawRuler(context, in: CGRect(x: 0, y: picture, width: Double(width), height: ruler), from: strip.from, to: strip.to)
        if let levels = strip.levels {
            context.setFillColor(CGColor(red: 0.35, green: 0.95, blue: 0.55, alpha: 1))
            for column in 0..<width {
                let seconds = strip.from + Double(column) / Double(width) * span
                let index = Int((seconds - strip.levelsFrom) / levels.window)
                guard levels.values.indices.contains(index) else { continue }
                let level = min(1, max(0, (levels.values[index] + 60) / 60))
                let bar = level * wave
                context.fill(CGRect(x: Double(column), y: waveTop + (wave - bar) / 2, width: 1, height: max(1, bar)))
            }
        }
        context.setFillColor(CGColor(red: 1, green: 0.4, blue: 0.2, alpha: 1))
        for mark in strip.marks where mark >= strip.from && mark <= strip.to {
            context.fill(CGRect(x: x(mark) - 1, y: 0, width: 2, height: Double(height)))
        }
        for (index, word) in strip.words.enumerated() where word.end > strip.from && word.start < strip.to {
            let line = index.isMultiple(of: 2) ? 0.0 : 1.0
            label(word.text, at: CGPoint(x: x(max(word.start, strip.from)), y: waveTop + wave + 4 + line * 20),
                  Style(size: 13, anchor: .top), context: context)
        }
        return context.makeImage()
    }

    private static func drawRuler(_ context: CGContext, in rect: CGRect, from: Double, to: Double) {
        let span = to - from, top = rect.minY
        let step = [0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300].first { span / $0 <= 12 } ?? 600
        var tick = (from / step).rounded(.up) * step
        context.setFillColor(CGColor(gray: 0.6, alpha: 1))
        while tick <= to {
            let position = (tick - from) / span * rect.width
            context.fill(CGRect(x: position, y: top, width: 1, height: 6))
            label(clock(tick), at: CGPoint(x: position + 2, y: top + 4),
                  Style(size: 11, colour: CGColor(gray: 0.8, alpha: 1), anchor: .top), context: context)
            tick += step
        }
    }

    /// `m:ss.s`.
    public static func clock(_ seconds: Double) -> String {
        let tenths = Int((max(0, seconds) * 10).rounded())
        return String(format: "%d:%02d.%d", tenths / 600, tenths / 10 % 60, tenths % 10)
    }

    // MARK: Drawing (top-left origin)

    /// An sRGB bitmap; `flipped` puts the origin top-left for layout.
    private static func canvas(_ width: Int, _ height: Int, flipped: Bool = true) -> CGContext? {
        guard width > 0, height > 0, width <= 16_384, height <= 16_384,
            let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        if flipped {
            context.translateBy(x: 0, y: Double(height))
            context.scaleBy(x: 1, y: -1)
        }
        return context
    }

    private static func fill(_ context: CGContext, _ rect: CGRect, grey: Double) {
        context.setFillColor(CGColor(gray: grey, alpha: 1))
        context.fill(rect)
    }

    @discardableResult
    private static func draw(_ image: CGImage, fittedIn rect: CGRect, context: CGContext) -> CGRect {
        let scale = min(rect.width / Double(image.width), rect.height / Double(image.height))
        let size = CGSize(width: Double(image.width) * scale, height: Double(image.height) * scale)
        let origin = CGPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2)
        context.saveGState()
        context.interpolationQuality = .high
        context.translateBy(x: origin.x, y: origin.y + size.height)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(origin: .zero, size: size))
        context.restoreGState()
        return CGRect(origin: origin, size: size)
    }

    /// The covered zones of a vertical platform (top bar, caption bar, side buttons) or the title-safe margin of a
    /// landscape one, shaded over `picture`.
    private static func drawZones(_ zones: SafeArea, over picture: CGRect, context: CGContext) {
        context.setFillColor(CGColor(red: 1, green: 0.2, blue: 0.2, alpha: 0.28))
        if zones.top > 0 || zones.bottom > 0 || zones.sideWidth > 0 {
            context.fill(CGRect(x: picture.minX, y: picture.minY, width: picture.width, height: picture.height * zones.top))
            context.fill(CGRect(
                x: picture.minX, y: picture.maxY - picture.height * zones.bottom, width: picture.width,
                height: picture.height * zones.bottom))
            let sideHeight = picture.height * zones.sideHeight
            context.fill(CGRect(
                x: picture.maxX - picture.width * zones.sideWidth,
                y: picture.maxY - picture.height * zones.bottom - sideHeight, width: picture.width * zones.sideWidth,
                height: sideHeight))
        } else if zones.margin > 0 {
            context.setStrokeColor(CGColor(red: 1, green: 0.2, blue: 0.2, alpha: 0.8))
            context.setLineWidth(1)
            context.stroke(picture.insetBy(dx: picture.width * zones.margin, dy: picture.height * zones.margin))
        }
    }

    private enum Anchor { case top, bottom }

    private struct Style {
        var size: Double
        var colour: CGColor = CGColor(gray: 1, alpha: 1)
        var anchor: Anchor
    }

    /// Text on a dark box; `point` is its top-left (`top`) or bottom-left (`bottom`) corner.
    private static func label(_ text: String, at point: CGPoint, _ style: Style, context: CGContext) {
        let (size, colour, anchor) = (style.size, style.colour, style.anchor)
        let font = CTFontCreateWithName("Menlo-Bold" as CFString, size, nil)
        let attributed = NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): colour,
        ])
        let line = CTLineCreateWithAttributedString(attributed)
        let bounds = CTLineGetImageBounds(line, context)
        let ascent = CTFontGetAscent(font), descent = CTFontGetDescent(font)
        let boxHeight = ascent + descent + 4
        let top = anchor == .top ? point.y : point.y - boxHeight
        context.setFillColor(CGColor(gray: 0, alpha: 0.6))
        context.fill(CGRect(x: point.x - 2, y: top, width: max(bounds.width, 1) + 6, height: boxHeight))
        context.saveGState()
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        context.textPosition = CGPoint(x: point.x + 1, y: top + 2 + ascent)
        CTLineDraw(line, context)
        context.restoreGState()
    }
}
