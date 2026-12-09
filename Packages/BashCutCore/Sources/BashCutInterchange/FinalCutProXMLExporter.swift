import BashCutProject
import Foundation

/// FCPXML 1.11 for Final Cut Pro and DaVinci Resolve: the main track as the primary storyline (clips, gaps,
/// transitions), every other layer anchored on a lane, speed as a time map, markers and captions as titles.
/// Times are exact rational seconds built from integer frames and the rational frame rates.
public struct FinalCutProXMLExporter: TimelineExporter {
    public let id = "fcpxml"
    public let title = "Final Cut Pro XML"
    public let fileExtension = "fcpxml"
    /// Relative media paths resolve against this folder (the project's); without it they stay relative.
    private let mediaRoot: URL?

    public init(mediaRoot: URL? = nil) { self.mediaRoot = mediaRoot }

    public func data(for project: Project) throws -> Data {
        try project.validate()
        return Data(FCPXMLBuilder(project: project, mediaRoot: mediaRoot).document().utf8)
    }
}

/// An exact fraction of a second.
struct FCPRational: Equatable {
    var numerator: Int
    var denominator: Int

    init(_ numerator: Int, _ denominator: Int = 1) {
        var n = numerator
        var d = denominator
        if d < 0 { n = -n; d = -d }
        let divisor = Self.gcd(abs(n), d)
        self.numerator = divisor > 1 ? n / divisor : n
        self.denominator = divisor > 1 ? d / divisor : d
    }

    private static func gcd(_ a: Int, _ b: Int) -> Int {
        var (a, b) = (a, b)
        while b != 0 { (a, b) = (b, a % b) }
        return max(a, 1)
    }

    static func + (lhs: FCPRational, rhs: FCPRational) -> FCPRational {
        FCPRational(lhs.numerator * rhs.denominator + rhs.numerator * lhs.denominator, lhs.denominator * rhs.denominator)
    }

    var text: String {
        if numerator == 0 { return "0s" }
        return denominator == 1 ? "\(numerator)s" : "\(numerator)/\(denominator)s"
    }
}

private struct FCPElement {
    var xml: String
    var offset: Int
    var duration: Int
    var start: FCPRational
    var speed: Int  // thousandths
    var isTransition = false
}

private struct FCPPlacement {
    var item: Item
    var lane: Int
}

private struct FCPBuilder {
    let project: Project
    let mediaRoot: URL?
    let fps: FrameRate
    var assets: [String: Int] = [:]
    var needsTitleEffect = false
    var needsDissolveEffect = false
    var styleCount = 0
}

struct FCPXMLBuilder {
    private var state: FCPBuilder
    private let mediaByID: [String: Media]

    init(project: Project, mediaRoot: URL?) {
        state = FCPBuilder(project: project, mediaRoot: mediaRoot, fps: project.fps)
        mediaByID = Dictionary(project.media.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    func document() -> String {
        var builder = self
        return builder.build()
    }
}

private extension FCPXMLBuilder {
    var project: Project { state.project }
    var fps: FrameRate { state.fps }

    /// `frames` project frames as seconds.
    func time(_ frames: Int) -> FCPRational { FCPRational(frames * fps.denominator, fps.numerator) }

    func escape(_ text: String) -> String {
        var result = ""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            case "\"": result += "&quot;"
            case "'": result += "&apos;"
            case "\n": result += "&#10;"
            case "\t", "\r": result += " "
            default:
                if scalar.value >= 0x20 && scalar.value != 0xFFFE && scalar.value != 0xFFFF {
                    result.unicodeScalars.append(scalar)
                }
            }
        }
        return result
    }

    func attr(_ name: String, _ value: String) -> String { " \(name)=\"\(escape(value))\"" }

    func frameDuration(_ rate: FrameRate) -> String {
        FCPRational(rate.denominator, max(rate.numerator, 1)).text
    }

    func audioRate(_ hertz: Int) -> String? {
        switch hertz {
        case 32000: "32k"
        case 44100: "44.1k"
        case 48000: "48k"
        case 88200: "88.2k"
        case 96000: "96k"
        case 176_400: "176.4k"
        case 192_000: "192k"
        default: nil
        }
    }

    /// The speed as thousandths: the exact rational the time map uses.
    func speedMilli(_ item: Item) -> Int { max(1, Int((item.speed * 1000).rounded())) }

    func sourceStart(_ item: Item, media: Media?) -> FCPRational {
        let rate = media?.fps ?? fps
        return FCPRational(item.sourceIn * rate.denominator, max(rate.numerator, 1))
    }

    /// Time in a spine element's own timeline for timeline frame `frame`.
    func local(_ element: FCPElement, at frame: Int) -> FCPRational {
        let elapsed = FCPRational((frame - element.offset) * fps.denominator * element.speed, fps.numerator * 1000)
        return element.start + elapsed
    }

    mutating func build() -> String {
        let total = max(project.duration, 1)
        let spineTrack = project.tracks.first { $0.kind == TrackKind.video && $0.role == TrackRole.main }
        var placements: [FCPPlacement] = []
        var spineItems: [Item] = []
        var positive = 0
        var negative = 0
        for track in project.tracks {
            let lanes = Self.lanes(for: track.items.filter(isExportable))
            for (index, items) in lanes.enumerated() {
                if track.id == spineTrack?.id, index == 0 {
                    spineItems = items
                    continue
                }
                if track.kind == TrackKind.audio {
                    let kept = items.filter { !audioSkipsLinked($0) }
                    guard !kept.isEmpty else { continue }
                    negative -= 1
                    placements += kept.map { FCPPlacement(item: $0, lane: negative) }
                } else {
                    positive += 1
                    placements += items.map { FCPPlacement(item: $0, lane: positive) }
                }
            }
        }
        var elements = spineElements(spineItems, total: total)
        // Anchored layers and markers hang on the spine element that holds their start.
        var children = Array(repeating: "", count: elements.count)
        for placement in placements.sorted(by: { ($0.item.at, $0.lane) < ($1.item.at, $1.lane) }) {
            let index = owner(of: placement.item.at, in: elements)
            children[index] += anchored(placement, in: elements[index])
        }
        for marker in project.markers.sorted(by: { ($0.at, $0.id) < ($1.at, $1.id) }) {
            let index = owner(of: marker.at, in: elements)
            children[index] += markerXML(marker, in: elements[index])
        }
        for index in elements.indices {
            elements[index].xml = elements[index].xml.replacingOccurrences(of: Self.slotLine, with: children[index])
        }
        let spine = elements.map(\.xml).joined()
        let format = "    <format id=\"r1\"\(attr("name", "BashCut"))\(attr("frameDuration", frameDuration(fps)))"
            + "\(attr("width", String(project.width)))\(attr("height", String(project.height)))"
            + "\(attr("colorSpace", "1-1-1 (Rec. 709)"))/>\n"
        let sequence = "<sequence format=\"r1\"\(attr("duration", time(total).text))\(attr("tcStart", "0s"))"
            + "\(attr("tcFormat", "NDF"))\(attr("audioLayout", "stereo"))"
            + (audioRate(project.storageSampleRate).map { attr("audioRate", $0) } ?? "") + ">"
        var out = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<!DOCTYPE fcpxml>\n<fcpxml version=\"1.11\">\n  <resources>\n"
        out += format + resourcesXML()
        out += "  </resources>\n  <library>\n    <event\(attr("name", project.name))>\n"
        out += "      <project\(attr("name", project.name))>\n        \(sequence)\n          <spine>\n"
        out += spine
        out += "          </spine>\n        </sequence>\n      </project>\n    </event>\n  </library>\n</fcpxml>\n"
        return out
    }

    static let slotLine = "              <!--children-->\n"

    func isExportable(_ item: Item) -> Bool {
        if !item.text.isEmpty { return true }
        guard let id = item.mediaID, mediaByID[id] != nil else { return false }
        return true
    }

    /// An audio layer item whose picture clip already carries its sound.
    func audioSkipsLinked(_ item: Item) -> Bool { item.fields["linkedVideo"]?.string != nil }

    static func lanes(for items: [Item]) -> [[Item]] {
        var result: [[Item]] = []
        for item in items.sorted(by: { ($0.at, $0.id) < ($1.at, $1.id) }) {
            if let index = result.firstIndex(where: { ($0.last?.end ?? 0) <= item.at }) {
                result[index].append(item)
            } else {
                result.append([item])
            }
        }
        return result
    }

    func owner(of frame: Int, in elements: [FCPElement]) -> Int {
        let real = elements.indices.filter { !elements[$0].isTransition }
        if let hit = real.first(where: { frame >= elements[$0].offset && frame < elements[$0].offset + elements[$0].duration }) {
            return hit
        }
        return frame < (elements[real[0]].offset) ? real[0] : real[real.count - 1]
    }

    // MARK: Spine

    mutating func spineElements(_ items: [Item], total: Int) -> [FCPElement] {
        guard !items.isEmpty else {
            return [FCPElement(
                xml: "            <gap\(attr("name", "Gap"))\(attr("offset", "0s"))\(attr("start", "0s"))"
                    + "\(attr("duration", time(total).text))>\n" + Self.slotLine + "            </gap>\n",
                offset: 0, duration: total, start: FCPRational(0), speed: 1000)]
        }
        var elements: [FCPElement] = []
        var cursor = 0
        var previous: (item: Item, index: Int)?
        let transitionByTo = Dictionary(
            project.transitions.map { ($0.toItemID, $0) }, uniquingKeysWith: { first, _ in first })
        for item in items {
            if item.at > cursor {
                let gap = item.at - cursor
                elements.append(FCPElement(
                    xml: "            <gap\(attr("name", "Gap"))\(attr("offset", time(cursor).text))\(attr("start", "0s"))"
                        + "\(attr("duration", time(gap).text))>\n" + Self.slotLine + "            </gap>\n",
                    offset: cursor, duration: gap, start: FCPRational(0), speed: 1000))
                previous = nil
            }
            if let transition = transitionByTo[item.id], let previous, previous.item.id == transition.fromItemID,
                previous.item.end == item.at
            {
                elements.append(transitionElement(transition, at: item.at))
            }
            elements.append(spineClip(item))
            previous = (item, elements.count - 1)
            cursor = item.end
        }
        return elements
    }

    mutating func transitionElement(_ transition: TimelineTransition, at cut: Int) -> FCPElement {
        state.needsDissolveEffect = true
        // The transition straddles the cut: half before it and half after.
        let start = FCPRational(2 * cut - transition.duration, 2)
        let offset = FCPRational(start.numerator * fps.denominator, start.denominator * fps.numerator)
        let xml = "            <transition\(attr("name", transition.kind))\(attr("offset", offset.text))"
            + "\(attr("duration", time(transition.duration).text))>\n"
            + "              <filter-video ref=\"rDissolve\"\(attr("name", "Cross Dissolve"))/>\n"
            + "            </transition>\n"
        return FCPElement(
            xml: xml, offset: cut, duration: 0, start: FCPRational(0), speed: 1000, isTransition: true)
    }

    mutating func spineClip(_ item: Item) -> FCPElement {
        let (xml, start, speed) = clipXML(item, lane: 0, indent: "            ", slot: true)
        return FCPElement(xml: xml, offset: item.at, duration: item.duration, start: start, speed: speed)
    }

    // MARK: Anchored items and markers

    mutating func anchored(_ placement: FCPPlacement, in parent: FCPElement) -> String {
        let item = placement.item
        let offset = local(parent, at: item.at)
        return clipXML(item, lane: placement.lane, indent: "              ", offset: offset).xml
    }

    func markerXML(_ marker: TimelineMarker, in parent: FCPElement) -> String {
        let value = marker.label.isEmpty ? marker.kind : marker.label
        let note = marker.label.isEmpty || marker.kind.isEmpty ? "" : attr("note", marker.kind)
        return "              <marker\(attr("start", local(parent, at: marker.at).text))"
            + "\(attr("duration", time(1).text))\(attr("value", value))\(note)/>\n"
    }

    // MARK: Clips and titles

    /// A clip or title element, its source start and its speed in thousandths.
    mutating func clipXML(
        _ item: Item, lane: Int, indent: String, offset: FCPRational? = nil, slot: Bool = false
    ) -> (xml: String, start: FCPRational, speed: Int) {
        let offsetText = (offset ?? time(item.at)).text
        let laneText = lane == 0 ? "" : attr("lane", String(lane))
        if !item.text.isEmpty {
            let title = titleXML(item, laneText: laneText, offsetText: offsetText, indent: indent, slot: slot)
            return (title, FCPRational(0), 1000)
        }
        let media = item.mediaID.flatMap { mediaByID[$0] }
        let start = sourceStart(item, media: media)
        let speed = speedMilli(item)
        let reference = "a\(assetIndex(media?.id ?? ""))"
        var head = "\(indent)<asset-clip\(attr("ref", reference))\(laneText)\(attr("offset", offsetText))"
            + "\(attr("name", item.text.isEmpty ? media?.fileName ?? item.id : item.text))"
            + "\(attr("start", start.text))\(attr("duration", time(item.duration).text))"
        if let media, media.kind == "audio" || lane < 0 {
            if media.kind != "audio" { head += attr("srcEnable", "audio") }
        } else if let media, media.hasAudio == true, item.fields["linkedAudio"]?.string == nil {
            head += attr("srcEnable", "video")
        }
        head += item.fields["enabled"] == .bool(false) ? attr("enabled", "0") : ""
        let slotLine = slot ? Self.slotLine : ""
        guard speed != 1000 else {
            return (slot ? head + ">\n" + slotLine + "\(indent)</asset-clip>\n" : head + "/>\n", start, speed)
        }
        let end = start + FCPRational(item.duration * fps.denominator * speed, fps.numerator * 1000)
        let body = "\(indent)  <timeMap>\n"
            + "\(indent)    <timept\(attr("time", "0s"))\(attr("value", start.text))\(attr("interp", "linear"))/>\n"
            + "\(indent)    <timept\(attr("time", time(item.duration).text))\(attr("value", end.text))"
            + "\(attr("interp", "linear"))/>\n\(indent)  </timeMap>\n"
        return (head + ">\n" + body + slotLine + "\(indent)</asset-clip>\n", start, speed)
    }

    mutating func titleXML(_ item: Item, laneText: String, offsetText: String, indent: String, slot: Bool) -> String {
        state.needsTitleEffect = true
        state.styleCount += 1
        let style = "ts\(state.styleCount)"
        return "\(indent)<title ref=\"rTitle\"\(laneText)\(attr("offset", offsetText))\(attr("name", item.text))"
            + "\(attr("start", "3600s"))\(attr("duration", time(item.duration).text))>\n"
            + "\(indent)  <text><text-style\(attr("ref", style))>\(escape(item.text))</text-style></text>\n"
            + "\(indent)  <text-style-def\(attr("id", style))><text-style\(attr("font", "Helvetica"))"
            + "\(attr("fontSize", "60"))\(attr("fontColor", "1 1 1 1"))\(attr("alignment", "center"))/></text-style-def>\n"
            + (slot ? Self.slotLine : "") + "\(indent)</title>\n"
    }

    // MARK: Resources

    mutating func assetIndex(_ mediaID: String) -> Int {
        if let existing = state.assets[mediaID] { return existing }
        let index = state.assets.count + 1
        state.assets[mediaID] = index
        return index
    }

    func resourcesXML() -> String {
        var out = ""
        for media in project.media {
            guard let index = state.assets[media.id] else { continue }
            let rate = media.fps
            let hasVideo = media.kind == "video" || media.kind == "image"
            let duration = media.isImage ? FCPRational(0)
                : FCPRational(media.frames * rate.denominator, max(rate.numerator, 1))
            var asset = "    <asset id=\"a\(index)\"\(attr("name", media.fileName))\(attr("start", "0s"))"
                + "\(attr("duration", duration.text))\(attr("hasVideo", hasVideo ? "1" : "0"))"
                + "\(attr("hasAudio", media.kind == "image" ? "0" : (media.hasAudio == false ? "0" : "1")))"
            if hasVideo { asset += " format=\"f\(index)\"" }
            asset += ">\n      <media-rep kind=\"original-media\"\(attr("src", sourceURL(media)))/>\n    </asset>\n"
            if hasVideo {
                var format = "    <format id=\"f\(index)\""
                if !media.isImage { format += attr("frameDuration", frameDuration(rate)) }
                if let width = media.width, let height = media.height {
                    format += attr("width", String(width)) + attr("height", String(height))
                }
                out += format + "/>\n"
            }
            out += asset
        }
        if state.needsTitleEffect {
            let uid = ".../Titles.localized/Bumper:Opener.localized/Basic Title.localized/Basic Title.moti"
            out += "    <effect id=\"rTitle\"\(attr("name", "Basic Title"))\(attr("uid", uid))/>\n"
        }
        if state.needsDissolveEffect {
            out += "    <effect id=\"rDissolve\"\(attr("name", "Cross Dissolve"))\(attr("uid", "FxPlug:4731E73A-8DAC-4113-9A30-AE85B1761265"))/>\n"
        }
        return out
    }

    func sourceURL(_ media: Media) -> String {
        let path = media.path
        if path.hasPrefix("/") { return URL(fileURLWithPath: path).absoluteString }
        if let mediaRoot = state.mediaRoot { return mediaRoot.appendingPathComponent(path).standardizedFileURL.absoluteString }
        return path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
    }
}

private extension Project {
    var storageSampleRate: Int { self["format"]?.object["sampleRate"]?.int ?? 48000 }
}
