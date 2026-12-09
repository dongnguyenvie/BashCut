import AVFoundation
import BashCutProject
import BashCutTestSupport
import Testing

@testable import BashCutEngine

/// A frame the compositor could not read only said "code 2"; the error now names the item, track, media and frames.
struct RenderFrameErrorTests {
    @Test("Each video layer carries the item, track and media it shows")
    func layersNameTheirItem() async throws {
        let (directory, project) = try await Self.fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let snapshot = try await CompositionBuilder().build(project, root: directory)
        let sources = snapshot.videoComposition.instructions
            .compactMap { $0 as? FrameInstruction }
            .flatMap(\.layers)
            .compactMap { layer -> LayerSource? in
                guard case .video(let video) = layer else { return nil }
                return video.source
            }
        let source = try #require(sources.first)
        #expect(source.itemID == "a")
        #expect(source.trackID == "v1")
        #expect(source.mediaID == "m")
        #expect(source.mediaPath.hasSuffix("clip.mov"))
        #expect(source.sourceIn == 6)
        // 30 fps project, 30 fps source: timeline frame 10 of an item at 0 with sourceIn 6 shows source frame 16.
        #expect(source.sourceFrame(at: 10) == 16)
    }

    @Test("The source frame follows speed and media rate, and a held frame stays put")
    func sourceFrameMath() {
        var source = LayerSource(
            itemID: "a", trackID: "v1", trackName: "Main", mediaID: "m", mediaPath: "media/a.mov", at: 100,
            sourceIn: 50, speed: 2, projectFPS: 30, mediaFPS: 60)
        // 15.5 frames (the middle of frame 15) into the item at 2x: 1.033 s of source at 60 fps.
        #expect(source.sourceFrame(at: 115) == 112)
        source.heldFrame = 7
        #expect(source.sourceFrame(at: 115) == 7)
        let error = RenderFrameError(frame: 115, reason: "source frame missing", source: source)
        let text = error.localizedDescription
        for part in ["frame 115", "item a", "track v1", "\"Main\"", "media m", "media/a.mov", "source frame 7"] {
            #expect(text.contains(part), "\(text)")
        }
    }

    @Test("An export whose layer frames are missing past the tolerance fails naming the item and frames")
    func exportNamesMissingFrame() async throws {
        let (directory, copy) = try await Self.brokenLane(tolerance: 0)
        defer { try? FileManager.default.removeItem(at: directory) }
        let output = directory.appendingPathComponent("export.mp4")
        do {
            _ = try await Exporter().export(copy, to: output, settings: ExportSettings(preset: .quickDraft))
            Issue.record("The export should fail")
        } catch let error as RenderFrameError {
            #expect(error.frame == 20)
            #expect(error.source?.itemID == "a")
            #expect(error.source?.sourceFrame(at: error.frame) == 26)
            #expect(error.localizedDescription.contains("item a on track v1"), "\(error.localizedDescription)")
            #expect(error.reason.contains("first at frame 20"), "\(error.reason)")
        }
        #expect(!FileManager.default.fileExists(atPath: output.path))
    }

    @Test("A gap longer than the tolerance fails saying where skipping began and how many frames were skipped")
    func exportNamesWhereSkippingBegan() async throws {
        let (directory, copy) = try await Self.brokenLane(tolerance: 5)
        defer { try? FileManager.default.removeItem(at: directory) }
        let output = directory.appendingPathComponent("export.mp4")
        do {
            _ = try await Exporter().export(copy, to: output, settings: ExportSettings(preset: .quickDraft))
            Issue.record("The export should fail")
        } catch let error as RenderFrameError {
            // One held picture covers frames 20–29: the tolerance runs out on that gap, not on a 6th compositor call.
            #expect(error.frame == 20)
            #expect(error.source?.itemID == "a")
            #expect(error.reason.contains("10 frames already drawn without a layer, first at frame 20"), "\(error.reason)")
            #expect(error.localizedDescription.contains("media m"), "\(error.localizedDescription)")
        }
        #expect(!FileManager.default.fileExists(atPath: output.path))
    }

    @Test("A few missing layer frames are drawn without the layer and the export finishes with a warning")
    func exportSkipsAFewMissingFrames() async throws {
        let (directory, copy) = try await Self.brokenLane(tolerance: RenderFailures.defaultTolerance)
        defer { try? FileManager.default.removeItem(at: directory) }
        let output = directory.appendingPathComponent("export.mp4")
        let receipt = try await Exporter().export(copy, to: output, settings: ExportSettings(preset: .quickDraft))
        #expect(FileManager.default.fileExists(atPath: output.path))
        // Frames 20–29 had no picture on item a's lane, however many pictures AVFoundation composed for them.
        #expect(receipt.skippedFrames == 10)
        #expect(copy.renderFailures.first == nil)
        #expect(receipt.warnings.count == 1)
        let warning = try #require(receipt.warnings.first)
        #expect(warning.hasPrefix("Frames 20–29: item a on track v1"), "\(warning)")
        #expect(warning.contains("drawn without its picture (media m"), "\(warning)")
        // The whole timeline was written: 40 frames at 30 fps.
        #expect(abs(receipt.duration - 40.0 / 30) < 0.005)
        let track = try #require(try await AVURLAsset(url: output).loadTracks(withMediaType: .video).first)
        let count = try await track.load(.timeRange).duration.seconds * 30
        #expect(abs(count - 40) < 1, "\(count)")
    }

    @Test("A real edit with a one-frame gap on an overlay lane exports all frames (#703)")
    func oneFrameGapOnOverlayExports() async throws {
        let (directory, base) = try await Self.fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let project = try base.applying(.group(label: "Gap", author: .user, ops: [
            .delete(item: "a", ripple: false),
            .insert(track: "v1", item: Item(id: "base", media: "m", at: 0, duration: 40, sourceIn: 6)),
            .insert(track: "v2", item: Item(id: "a", media: "m", at: 0, duration: 20, sourceIn: 6)),
            .insert(track: "v2", item: Item(id: "b", media: "m", at: 21, duration: 19)),
        ])).project
        let output = directory.appendingPathComponent("export.mp4")
        let snapshot = try await CompositionBuilder().build(project, root: directory, purpose: .export)
        let receipt = try await Exporter().export(snapshot, to: output, settings: ExportSettings(preset: .quickDraft))
        #expect(FileManager.default.fileExists(atPath: output.path))
        #expect(abs(receipt.duration - 40.0 / 30) < 0.005)
        let track = try #require(try await AVURLAsset(url: output).loadTracks(withMediaType: .video).first)
        let frames = try await track.load(.timeRange).duration.seconds * 30
        #expect(abs(frames - 40) < 1, "\(frames)")
    }

    @Test("A still grabbed from a preview build reports the layer it drew without a picture")
    func stillsReportMissingLayer() async throws {
        let (directory, copy) = try await Self.brokenLane(tolerance: .max)
        defer { try? FileManager.default.removeItem(at: directory) }
        let generator = AVAssetImageGenerator(asset: copy.composition)
        generator.videoComposition = copy.videoComposition
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        for frame in [5, 25] { _ = try await generator.image(at: CMTime(value: CMTimeValue(frame), timescale: 30)).image }
        #expect(copy.layerWarnings(at: [5]).isEmpty)
        let warnings = copy.layerWarnings(at: [5, 25])
        #expect(warnings.count == 1, "\(warnings)")
        #expect(warnings.first?.contains("item a on track v1") == true, "\(warnings)")
        #expect(warnings.first == copy.renderFailures.skips(at: 25).first?.description)
    }

    @Test("A frame drawn without a layer still shows the layer below it")
    func layerBelowStillDraws() async throws {
        let (directory, copy) = try await Self.brokenOverlay()
        defer { try? FileManager.default.removeItem(at: directory) }
        let output = directory.appendingPathComponent("export.mp4")
        let receipt = try await Exporter().export(copy, to: output, settings: ExportSettings(preset: .quickDraft))
        #expect(receipt.skippedFrames == 10)
        #expect(receipt.warnings.first?.hasPrefix("Frames 20–29: item a on track v2") == true, "\(receipt.warnings)")
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: output))
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let image = try await generator.image(at: CMTime(value: 25, timescale: 30)).image
        // The source picture is blue-violet (R 120, B 200); a frame with no layer at all would be black.
        let pixel = try Self.pixel(image, x: image.width / 2, y: image.height / 2)
        #expect(pixel[2] > 120 && pixel[0] > 60, "\(pixel)")
    }

    @Test("A skipped picture counts the frames it is held over, once per frame, naming every lane")
    func skipCountsHeldFrames() {
        let failures = RenderFailures(tolerance: 40)
        let error = { (frame: Int, item: String) in
            RenderFrameError(frame: frame, reason: "source frame missing", source: LayerSource(
                itemID: item, trackID: item, trackName: "", mediaID: "m", mediaPath: "m.mov", at: 0, sourceIn: 0,
                projectFPS: 30, mediaFPS: 30))
        }
        // Nothing changes over 20–29: one picture, held until the next composed frame.
        #expect(failures.skip(error(20, "a"), track: 1, holdTo: 30) == nil)
        #expect(failures.skip(error(20, "a"), track: 1, holdTo: 30) == nil)
        #expect(failures.advance(to: 30) == nil)
        #expect(failures.skippedCount == 10)
        // A hair gap at a clip's start: the source comes back on the next frame, not at the instruction's end.
        #expect(failures.skip(error(30, "b"), track: 2, holdTo: 60) == nil)
        #expect(failures.advance(to: 31) == nil)
        #expect(failures.skippedCount == 11)
        // Two lanes missing on one frame (tweening: every frame composed) count one frame and are both named.
        #expect(failures.skip(error(40, "a"), track: 1, holdTo: nil) == nil)
        #expect(failures.skip(error(40, "c"), track: 3, holdTo: nil) == nil)
        #expect(failures.advance(to: 41) == nil)
        #expect(failures.skip(error(41, "a"), track: 1, holdTo: nil) == nil)
        #expect(failures.skippedCount == 13)
        #expect(failures.skipped.map { [$0.source?.itemID ?? "", "\($0.start)", "\($0.end)"] } == [
            ["a", "20", "30"], ["b", "30", "31"], ["a", "40", "42"], ["c", "40", "41"],
        ])
        #expect(failures.skips(at: 41).map(\.source?.itemID) == ["a"])
        #expect(failures.warnings.first?.hasPrefix("Frames 20–29: item a on track a drawn without its picture") == true)
        #expect(failures.warnings.last?.hasPrefix("Frame 40: item c") == true)
    }

    @Test("Past the tolerance a skip fails, also when a held picture reaches the end")
    func skipTolerance() throws {
        let missing = { (frame: Int) in RenderFrameError(frame: frame, reason: "source frame missing") }
        let failures = RenderFailures(tolerance: 5)
        #expect(failures.skip(missing(5), track: 1, holdTo: nil) == nil)
        #expect(failures.skip(missing(20), track: 1, holdTo: 30) == nil)
        let error = try #require(failures.advance(to: 30))
        #expect(error.frame == 20)
        #expect(error.reason.contains("11 frames already drawn without a layer, first at frame 5"), "\(error.reason)")

        let held = RenderFailures(tolerance: 5)
        #expect(held.skip(missing(20), track: 1, holdTo: 40) == nil)
        let last = try #require(held.finish())
        #expect(last.reason.contains("20 frames"), "\(last.reason)")
        #expect(held.first == last)
    }

    @Test("A preview build never runs out of skips and counts only the frames asked")
    func previewSkips() {
        let failures = RenderFailures.preview()
        for frame in 0..<500 {
            #expect(failures.skip(RenderFrameError(frame: frame * 3, reason: "source frame missing"), track: 1, holdTo: 2_000) == nil)
        }
        #expect(failures.advance(to: 10_000) == nil)
        #expect(failures.finish() == nil)
        #expect(failures.skippedCount == 500)
        #expect(failures.skips(at: 300).count == 1)
        #expect(failures.skips(at: 301).isEmpty)
    }

    @Test("Preview builds skip without a limit; export builds keep the tolerance")
    func buildPurposes() async throws {
        let (directory, project) = try await Self.fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let preview = try await CompositionBuilder().build(project, root: directory, purpose: .preview)
        #expect(preview.renderFailures.tolerance == .max)
        #expect(!preview.renderFailures.holdsSkips)
        let export = try await CompositionBuilder().build(project, root: directory, purpose: .export)
        #expect(export.renderFailures.tolerance == RenderFailures.defaultTolerance)
        #expect(export.renderFailures.holdsSkips)
    }

    /// Item a (frames 0–20) and b (30–40) on one track, with item a's layer also asked for in the gap, where its
    /// lane is empty: frames 20–29 never arrive.
    private static func brokenLane(tolerance: Int) async throws -> (URL, CompositionSnapshot) {
        let (directory, base) = try await fixture()
        let project = try base.applying(
            .insert(track: "v1", item: Item(id: "b", media: "m", at: 30, duration: 10))).project
        let snapshot = try await CompositionBuilder().build(project, root: directory)
        let instructions = snapshot.videoComposition.instructions.compactMap { $0 as? FrameInstruction }
        let first = try #require(instructions.first?.layers.first)
        let failures = RenderFailures(tolerance: tolerance)
        return (directory, broken(snapshot, failures: failures) { $0.layers.isEmpty ? [first] : $0.layers })
    }

    /// Item base (frames 0–40) on v1 under items a (0–20) and b (30–40) on v2, with a's layer also asked for in the
    /// gap, where its lane is empty: a's frames 20–29 never arrive, base's do.
    private static func brokenOverlay() async throws -> (URL, CompositionSnapshot) {
        let (directory, base) = try await fixture()
        let project = try base.applying(.group(label: "Overlay", author: .user, ops: [
            .delete(item: "a", ripple: false),
            .insert(track: "v1", item: Item(id: "base", media: "m", at: 0, duration: 40, sourceIn: 6)),
            .insert(track: "v2", item: Item(id: "a", media: "m", at: 0, duration: 20, sourceIn: 6)),
            .insert(track: "v2", item: Item(id: "b", media: "m", at: 30, duration: 10)),
        ])).project
        let snapshot = try await CompositionBuilder().build(project, root: directory)
        let instructions = snapshot.videoComposition.instructions.compactMap { $0 as? FrameInstruction }
        let overlay = try #require(instructions.first?.layers.first {
            if case .video(let video) = $0 { return video.source?.itemID == "a" }
            return false
        })
        return (directory, broken(snapshot, failures: RenderFailures()) {
            $0.layers.count == 1 ? $0.layers + [overlay] : $0.layers
        })
    }

    /// `snapshot` with each instruction's layers replaced by `layers`, all logging to `failures`.
    private static func broken(
        _ snapshot: CompositionSnapshot, failures: RenderFailures, layers: (FrameInstruction) -> [VisualLayer]
    ) -> CompositionSnapshot {
        let broken = AVMutableVideoComposition()
        broken.customVideoCompositorClass = BashCutCompositor.self
        broken.renderSize = snapshot.videoComposition.renderSize
        broken.frameDuration = snapshot.videoComposition.frameDuration
        broken.instructions = snapshot.videoComposition.instructions.compactMap { $0 as? FrameInstruction }.map {
            FrameInstruction(range: $0.timeRange, layers: layers($0), failures: failures, fps: 30)
        }
        return CompositionSnapshot(
            composition: snapshot.composition, videoComposition: broken, audioMix: snapshot.audioMix,
            renderFailures: failures)
    }

    private static func pixel(_ image: CGImage, x: Int, y: Int) throws -> [UInt8] {
        var result = [UInt8](repeating: 0, count: 4)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        try result.withUnsafeMutableBytes { bytes in
            let context = try #require(CGContext(
                data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: -x, y: -(image.height - 1 - y), width: image.width, height: image.height))
        }
        return result
    }

    private static func fixture() async throws -> (URL, Project) {
        let directory = try TestFixtures.temporaryDirectory("render-frame-error")
        let source = directory.appendingPathComponent("clip.mov")
        try await SourceEdgeMovie.write(
            .init(pictures: 60, frame: CMTime(value: 1, timescale: 30), audioSeconds: 2), to: source)
        let media = try await SourceEdgeMovie.media(source, count: .pictures)
        let project = try Project(name: "Render error").applying(
            .group(label: "Fixture", author: .user, ops: [
                .setFormat(width: 320, height: 180),
                .addMedia(media),
                .insert(track: "v1", item: Item(id: "a", media: "m", at: 0, duration: 20, sourceIn: 6)),
            ])).project
        return (directory, project)
    }
}
