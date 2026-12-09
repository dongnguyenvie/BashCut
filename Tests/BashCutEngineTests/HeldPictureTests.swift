@preconcurrency import AVFoundation
import BashCutProject
import BashCutTestSupport
import Foundation
import Testing

@testable import BashCutEngine

/// A clip whose frames stop reaching the compositor (#733): the export used to repeat its last picture to the end and
/// finish without a word. Damaged samples stand in for a decoder that fails under load; both leave AVFoundation with
/// no new source frame to compose.
struct HeldPictureTests {
    @Test("Frames that never decode fail the export naming the item instead of repeating its last picture")
    func undecodedFramesFail() async throws {
        let (directory, snapshot) = try await Self.damagedTail()
        defer { try? FileManager.default.removeItem(at: directory) }
        let output = directory.appendingPathComponent("export.mp4")
        do {
            let receipt = try await Exporter().export(snapshot, to: output, settings: ExportSettings(preset: .quickDraft))
            Issue.record("The export should fail, it repeated a picture: \(receipt.warnings)")
        } catch let error as RenderFrameError {
            #expect((29...34).contains(error.frame), "\(error)")
            #expect(error.source?.itemID == "a")
            #expect(error.localizedDescription.contains("item a on track v1"), "\(error.localizedDescription)")
        }
        #expect(!FileManager.default.fileExists(atPath: output.path))
    }

    @Test("Within the tolerance, the repeated frames are counted and named in the receipt")
    func undecodedFramesWarn() async throws {
        let (directory, built) = try await Self.damagedTail()
        defer { try? FileManager.default.removeItem(at: directory) }
        let snapshot = CompositionSnapshot(
            composition: built.composition, videoComposition: built.videoComposition, audioMix: built.audioMix,
            renderFailures: RenderFailures(tolerance: .max))
        let receipt = try await Exporter().export(
            snapshot, to: directory.appendingPathComponent("export.mp4"), settings: ExportSettings(preset: .quickDraft))
        #expect((26...31).contains(receipt.skippedFrames), "\(receipt.skippedFrames)")
        #expect(receipt.warnings.count == 1, "\(receipt.warnings)")
        let warning = try #require(receipt.warnings.first)
        #expect(warning.contains("–59: item a on track v1"), "\(warning)")
        #expect(warning.contains("repeated its last picture"), "\(warning)")
        #expect(warning.contains("media bad bad.mov"), "\(warning)")
    }

    @Test("Repeats the source itself makes are not flagged: slow motion and a variable frame rate recording")
    func sourceRepeatsPass() async throws {
        let directory = try TestFixtures.temporaryDirectory("held-picture-sparse")
        defer { try? FileManager.default.removeItem(at: directory) }
        // A screen recording sends frames only when the screen changes: none for frames 10–29.
        try await PictureSamplerTests.writeMovie(
            to: directory.appendingPathComponent("sparse.mov"), frames: 40, flat: true, at: { $0 < 10 ? $0 : $0 + 20 },
            shade: { 8 + 4 * $0 })
        try await PictureSamplerTests.writeMovie(to: directory.appendingPathComponent("slow.mov"), frames: 30, flat: true) {
            8 + 4 * $0
        }
        // One clip per export: under heavy load AVFoundation can stop sending a second file's frames on a shared
        // lane, the very failure this check reports.
        for (id, frames, speed) in [("sparse", 60, 1.0), ("slow", 30, 0.25)] {
            var project = try Project(name: "Repeats", fps: FrameRate(30, 1)).applying(.setFormat(width: 320, height: 180))
                .project
            project = try project.applying(.group(label: "Fixture", author: .user, ops: [
                .addMedia(PictureSamplerTests.media(id, "\(id).mov", frames: frames)),
                .insert(track: "v1", item: Item(id: "a", media: id, at: 0, duration: id == "slow" ? 10 : frames)),
                .setSpeed(item: "a", speed: speed, keepDuration: false),
            ])).project
            let snapshot = try await CompositionBuilder().build(project, root: directory)
            let receipt = try await Exporter().export(
                snapshot, to: directory.appendingPathComponent("\(id).mp4"), settings: ExportSettings(preset: .quickDraft))
            #expect(receipt.skippedFrames == 0, "\(id)")
            #expect(receipt.warnings.isEmpty, "\(id): \(receipt.warnings)")
        }
    }

    @Test("Clips of many files cut back to back export each file's every picture (#733)")
    func manyFilesBackToBack() async throws {
        let directory = try TestFixtures.temporaryDirectory("held-picture-files")
        defer { try? FileManager.default.removeItem(at: directory) }
        // On one shared lane each join lost the new file's first picture: 15 joins ran past the export's tolerance.
        // (Clips of 4 frames lost none: how far ahead the next file is opened decides it.)
        let (files, frames) = (16, 20)
        var ops: [EditOperation] = []
        for index in 0..<files {
            try await PictureSamplerTests.writeMovie(
                to: directory.appendingPathComponent("f\(index).mov"), frames: frames, flat: true, width: 1280, height: 720
            ) { _ in 20 + 12 * index }
            ops.append(.addMedia(PictureSamplerTests.media("m\(index)", "f\(index).mov", frames: frames)))
            ops.append(.insert(track: "v1", item: Item(id: "c\(index)", media: "m\(index)", at: index * frames, duration: frames)))
        }
        var project = try Project(name: "Files", fps: FrameRate(30, 1)).applying(.setFormat(width: 320, height: 180)).project
        project = try project.applying(.group(label: "Fixture", author: .user, ops: ops)).project
        let snapshot = try await CompositionBuilder().build(project, root: directory)
        let output = directory.appendingPathComponent("files.mp4")
        let receipt = try await Exporter().export(snapshot, to: output, settings: ExportSettings(preset: .quickDraft))
        #expect(receipt.skippedFrames == 0 && receipt.warnings.isEmpty, "\(receipt.warnings)")
        // Each file's grey is 12 levels above the last: the picture changes on every join and nowhere else.
        let levels = try await Self.levels(output)
        let changes = zip(levels, levels.dropFirst()).enumerated().filter { $0.element.1 - $0.element.0 > 4 }.map { $0.offset + 1 }
        #expect(levels.count == files * frames)
        #expect(changes == Array(stride(from: frames, to: files * frames, by: frames)), "levels \(levels)")
    }

    /// Each exported frame's grey level at its centre, in order.
    private static func levels(_ url: URL) async throws -> [Int] {
        let asset = AVURLAsset(url: url)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        reader.add(output)
        #expect(reader.startReading())
        var levels: [Int] = []
        while let sample = output.copyNextSampleBuffer(), let picture = CMSampleBufferGetImageBuffer(sample) {
            CVPixelBufferLockBaseAddress(picture, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(picture, .readOnly) }
            let base = try #require(CVPixelBufferGetBaseAddress(picture)?.assumingMemoryBound(to: UInt8.self))
            let row = CVPixelBufferGetHeight(picture) / 2 * CVPixelBufferGetBytesPerRow(picture)
            levels.append(Int(base[row + CVPixelBufferGetWidth(picture) / 2 * 4 + 1]))
        }
        return levels
    }

    @Test("The constant frame grid notes the frames that repeated the previous picture")
    func gridNotesRepeats() throws {
        let frame = CMTime(value: 1, timescale: 30)
        let grid = ConstantFrames(end: CMTime(value: 6, timescale: 30), frame: frame)
        var pending = try [0, 1, 4].map { try Self.sample(at: CMTime(value: $0, timescale: 30), frame: frame) }
        let read = { pending.isEmpty ? nil : pending.removeFirst() }
        var written = 0
        while grid.next(read) != nil { written += 1 }
        #expect(written == 6)
        #expect(grid.repeated == IndexSet([2, 3, 5]))
    }

    private static func sample(at time: CMTime, frame: CMTime) throws -> CMSampleBuffer {
        var format: CMFormatDescription?
        CMVideoFormatDescriptionCreate(
            allocator: nil, codecType: kCMVideoCodecType_422YpCbCr8, width: 2, height: 2, extensions: nil,
            formatDescriptionOut: &format)
        var timing = CMSampleTimingInfo(duration: frame, presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreate(
            allocator: nil, dataBuffer: nil, dataReady: true, makeDataReadyCallback: nil, refcon: nil,
            formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample)
        return try #require(sample)
    }

    /// Item a shows bad.mov (60 frames, 30 fps) whose samples from 31 on are damaged: they are in the file but never
    /// decode, so no picture after 30 reaches the compositor.
    private static func damagedTail() async throws -> (URL, CompositionSnapshot) {
        let directory = try TestFixtures.temporaryDirectory("held-picture")
        let good = directory.appendingPathComponent("good.mov"), bad = directory.appendingPathComponent("bad.mov")
        try await PictureSamplerTests.writeMovie(to: good, frames: 60, flat: true) { 8 + 4 * $0 }
        let asset = AVURLAsset(url: good)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let format = try #require(try await track.load(.formatDescriptions).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        let writer = try AVAssetWriter(outputURL: bad, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: format)
        writer.add(input)
        #expect(reader.startReading() && writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        var index = 0
        while let sample = output.copyNextSampleBuffer() {
            if index > 30, let block = CMSampleBufferGetDataBuffer(sample) {
                let junk = [UInt8](repeating: 0xA5, count: CMBlockBufferGetDataLength(block))
                let status = junk.withUnsafeBytes {
                    CMBlockBufferReplaceDataBytes(
                        with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: $0.count)
                }
                #expect(status == noErr)
            }
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(1)) }
            #expect(input.append(sample))
            index += 1
        }
        input.markAsFinished()
        await writer.finishWriting()
        #expect(writer.status == .completed, "\(String(describing: writer.error))")
        #expect(index >= 60, "\(index) samples")
        var project = try Project(name: "Damaged", fps: FrameRate(30, 1)).applying(.setFormat(width: 320, height: 180)).project
        project = try project.applying(.group(label: "Fixture", author: .user, ops: [
            .addMedia(PictureSamplerTests.media("bad", "bad.mov", frames: 60)),
            .insert(track: "v1", item: Item(id: "a", media: "bad", at: 0, duration: 60)),
        ])).project
        return (directory, try await CompositionBuilder().build(project, root: directory))
    }
}
