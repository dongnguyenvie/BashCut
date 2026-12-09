import AVFoundation
import BashCutProject
import BashCutTestSupport
import Foundation
import Testing

import BashCutEngine

/// Movies shaped like camera files whose picture and sound do not line up: sound running past the last picture, or
/// the first picture arriving after the sound starts.
enum SourceEdgeMovie {
    struct Shape {
        var pictures = 60
        /// One picture's length; 1001/30000 is 29.97 fps.
        var frame = CMTime(value: 1001, timescale: 30000)
        /// When the first picture starts.
        var videoStart = CMTime.zero
        var audioSeconds = 2.0
    }

    static func write(_ shape: Shape, to url: URL) async throws {
        let scratch = try TestFixtures.temporaryDirectory("edge-movie")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let tone = scratch.appendingPathComponent("tone.caf")
        try TestFixtures.writeTone(to: tone, seconds: shape.audioSeconds, tone: .init(frequency: 440, amplitude: 0.125))
        let toneAsset = AVURLAsset(url: tone)
        guard let toneTrack = try await toneAsset.loadTracks(withMediaType: .audio).first else { throw failure("tone") }
        let reader = try AVAssetReader(asset: toneAsset)
        let source = AVAssetReaderTrackOutput(track: toneTrack, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM])
        reader.add(source)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 160, AVVideoHeightKey: 90,
            AVVideoCompressionPropertiesKey: [AVVideoAllowFrameReorderingKey: false],
        ])
        video.mediaTimeScale = shape.frame.timescale
        let pixels = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 160, kCVPixelBufferHeightKey as String: 90,
        ])
        let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 1,
        ])
        writer.add(video)
        writer.add(audio)
        guard writer.startWriting(), reader.startReading() else { throw writer.error ?? failure("start") }
        writer.startSession(atSourceTime: .zero)
        try await append(shape, writer: writer, pixels: pixels, audio: audio, source: source)
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? failure("finish") }
    }

    /// How long the writer may go without taking a sample before the write counts as hung. It measures progress,
    /// not the whole write, so a slow machine under full parallel test load is not mistaken for a hang (#700).
    static let stallLimit = Duration.seconds(30)

    /// Feeds both inputs from the writer's own readiness callbacks on dispatch queues. The old loop polled
    /// `isReadyForMoreMediaData` with 1 ms `Task.sleep`s on the cooperative pool and gave the whole write 30 s: under
    /// full parallel load the pool's threads are busy with other tests, each poll resumed late, and the wall-clock
    /// limit ran out while the writer was ready and waiting (#700).
    private static func append(
        _ shape: Shape, writer: AVAssetWriter, pixels: AVAssetWriterInputPixelBufferAdaptor,
        audio: AVAssetWriterInput, source: AVAssetReaderTrackOutput
    ) async throws {
        let feed = Feed(writer: writer)
        let video = pixels.assetWriterInput
        var picture = 0
        let pictures = EdgeMovieLane(input: video, label: "video") {
            guard picture < shape.pictures else { return false }
            let time = shape.videoStart + CMTimeMultiply(shape.frame, multiplier: Int32(picture))
            guard pixels.append(try buffer(picture), withPresentationTime: time) else {
                throw writer.error ?? failure("picture")
            }
            picture += 1
            return true
        }
        let sound = EdgeMovieLane(input: audio, label: "audio") {
            guard let sample = source.copyNextSampleBuffer() else { return false }
            guard audio.append(sample) else { throw writer.error ?? failure("audio") }
            return true
        }
        // Both inputs are fed at once: the writer interleaves them and may hold one back until the other catches up.
        try await feed.run([pictures, sound], stallLimit: stallLimit)
    }

    /// Runs the input lanes and a watchdog that fails the write only when no lane has appended for `stallLimit`.
    private final class Feed: @unchecked Sendable {
        private let writer: AVAssetWriter
        private let lock = NSLock()
        private var lastProgress = ContinuousClock.now
        private var open = 0
        private var continuation: CheckedContinuation<Void, Error>?

        init(writer: AVAssetWriter) { self.writer = writer }

        func run(_ lanes: [EdgeMovieLane], stallLimit: Duration) async throws {
            let watchdog = Task { [self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(250))
                    let idle = lock.withLock { ContinuousClock.now - lastProgress }
                    if idle > stallLimit { finish(failure("stall: no sample taken for \(idle)")) }
                }
            }
            defer { watchdog.cancel() }
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.withLock {
                    self.continuation = continuation
                    open = lanes.count
                }
                for lane in lanes { start(lane) }
            }
        }

        private func start(_ lane: EdgeMovieLane) {
            lane.input.requestMediaDataWhenReady(on: lane.queue) { [self] in
                guard !lane.done else { return }
                do {
                    while lane.input.isReadyForMoreMediaData {
                        guard writer.status == .writing else { throw writer.error ?? failure("writer stopped") }
                        guard try lane.next() else {
                            lane.done = true
                            lane.input.markAsFinished()
                            laneFinished()
                            return
                        }
                        lock.withLock { lastProgress = .now }
                    }
                } catch {
                    lane.done = true
                    finish(error)
                }
            }
        }

        private func laneFinished() {
            let last = lock.withLock {
                open -= 1
                return open == 0
            }
            if last { finish(nil) }
        }

        private func finish(_ error: Error?) {
            let pending: CheckedContinuation<Void, Error>? = lock.withLock {
                defer { continuation = nil }
                return continuation
            }
            guard let pending else { return }
            if let error {
                writer.cancelWriting()
                pending.resume(throwing: error)
            } else {
                pending.resume()
            }
        }
    }

    /// Where a media record's `frames` comes from: the container duration (projects imported before #437) or the
    /// last picture (`MediaFrames`, what import records now).
    enum Count: String, CaseIterable, CustomTestStringConvertible {
        case duration, pictures
        var testDescription: String { rawValue }
    }

    /// The media record import makes (`ProjectDocument.importedMedia`).
    static func media(_ url: URL, id: String = "m", count: Count = .duration) async throws -> Media {
        let asset = AVURLAsset(url: url)
        guard let video = try await asset.loadTracks(withMediaType: .video).first else { throw failure("no video") }
        let nominal = Double(try await video.load(.nominalFrameRate))
        let fps: FrameRate = abs(nominal - 29.97) < 0.02 ? FrameRate()
            : abs(nominal - 23.976) < 0.02 ? FrameRate(24000, 1001) : FrameRate(Int(nominal.rounded()), 1)
        let frames = switch count {
        case .duration: Int((try await asset.load(.duration).seconds * fps.value).rounded(.down))
        case .pictures: try await MediaFrames.sourceFrames(of: asset, fps: fps)
        }
        return Media(fields: [
            "id": .string(id), "path": .string(url.lastPathComponent), "kind": .string("video"),
            "fps": fps.json, "frames": .integer(frames), "hasAudio": .bool(true),
        ])
    }

    private static func buffer(_ index: Int) throws -> CVPixelBuffer {
        var value: CVPixelBuffer?
        guard CVPixelBufferCreate(kCFAllocatorDefault, 160, 90, kCVPixelFormatType_32BGRA, nil, &value) == kCVReturnSuccess,
              let buffer = value else { throw failure("pixels") }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let bytes = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else {
            throw failure("pixels")
        }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        for row in 0..<90 {
            for column in 0..<160 {
                let offset = row * stride + column * 4
                bytes[offset] = 200
                bytes[offset + 1] = UInt8(60 + index % 100)
                bytes[offset + 2] = 120
                bytes[offset + 3] = 255
            }
        }
        return buffer
    }

    struct Failure: Error, CustomStringConvertible { let description: String }

    private static func failure(_ reason: String) -> Failure { Failure(description: "Source edge movie: \(reason)") }
}

/// One writer input and where its samples come from, for `SourceEdgeMovie`.
private final class EdgeMovieLane: @unchecked Sendable {
    let input: AVAssetWriterInput
    let queue: DispatchQueue
    /// Appends one sample; false when the lane has no more.
    let next: () throws -> Bool
    /// Touched only on `queue`.
    var done = false
    init(input: AVAssetWriterInput, label: String, next: @escaping () throws -> Bool) {
        self.input = input
        queue = DispatchQueue(label: "app.bashcut.tests.edge-movie.\(label)")
        self.next = next
    }
}
