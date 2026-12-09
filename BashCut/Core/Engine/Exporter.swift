@preconcurrency import AVFoundation
import BashCutProject

public actor Exporter {
    public init() {}

    public func export(_ snapshot: CompositionSnapshot, to url: URL) async throws -> ExportReceipt {
        try await performExport(snapshot, to: url, settings: nil, progress: { _ in })
    }

    public func export(
        _ snapshot: CompositionSnapshot, to url: URL, settings: ExportSettings,
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> ExportReceipt {
        try await performExport(snapshot, to: url, settings: settings, progress: progress)
    }

    /// Lossless 48 kHz stereo PCM for loudness measurement; no video reader or compositor is created.
    public func exportAudio(
        _ snapshot: CompositionSnapshot, to url: URL, progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> ExportReceipt {
        try await performExport(snapshot, to: url, settings: nil, audioOnly: true, progress: progress)
    }

    private func performExport(
        _ snapshot: CompositionSnapshot, to url: URL, settings: ExportSettings?, audioOnly: Bool = false,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> ExportReceipt {
        try Task.checkCancellation()
        try await MediaGate.exports.acquire()
        defer { MediaGate.exports.release() }
        let destination = try ExportDestination(url)
        defer { destination.discard() }
        let reader = try AVAssetReader(asset: snapshot.composition)
        let writer = try AVAssetWriter(outputURL: destination.partial, fileType: audioOnly ? .caf : settings?.preset.fileType ?? .mp4)
        writer.shouldOptimizeForNetworkUse = !audioOnly && (settings?.preset.fileType ?? .mp4) == .mp4
        var completed = false, releasedByTransfer = false
        defer {
            if !completed, !releasedByTransfer {
                reader.cancelReading()
                writer.cancelWriting()
            }
        }
        var pairs: [(AVAssetReaderOutput, AVAssetWriterInput)] = []
        if !audioOnly { pairs.append(try await videoPair(snapshot, reader: reader, writer: writer, settings: settings)) }
        let audioTracks = try await snapshot.composition.loadTracks(withMediaType: .audio)
        if !audioTracks.isEmpty {
            let audio = AVAssetReaderAudioMixOutput(
                audioTracks: audioTracks, audioSettings: Self.measurementPCM)
            // The limiter changes samples in place, so they must be our copy.
            audio.alwaysCopiesSampleData = settings?.limiterCeilingDb != nil
            audio.audioMix = snapshot.audioMix
            let input = AVAssetWriterInput(
                mediaType: .audio,
                outputSettings: audioOnly ? Self.measurementPCM : [
                    AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2,
                    AVEncoderBitRateKey: 320000,
                ])
            guard reader.canAdd(audio), writer.canAdd(input) else {
                throw ProjectError.invalid("Cannot configure audio export")
            }
            reader.add(audio)
            writer.add(input)
            pairs.append((audio, input))
        }
        guard !pairs.isEmpty else { throw ProjectError.invalid("Timeline has no audio to measure") }
        guard writer.startWriting(), reader.startReading() else {
            throw writer.error ?? reader.error ?? ProjectError.invalid("Export could not start")
        }
        writer.startSession(atSourceTime: .zero)
        progress(0)
        let limiter = settings?.limiterCeilingDb.map { LimiterBox(PeakLimiter(ceilingDb: $0, sampleRate: 48000, channels: 2)) }
        let grid: ConstantFrames?
        do {
            grid = try await transferSamples(
                pairs, snapshot: snapshot, reader: reader, writer: writer, limiter: limiter, progress: progress)
        } catch {
            // A stopped transfer cancels the reader and writer itself once no read is in flight; cancelling them
            // here under a still-blocked read crashed the app.
            releasedByTransfer = true
            throw error
        }
        // A layer missing up to the end of a span where nothing moved was held there: it counts only now.
        if !audioOnly, let exceeded = snapshot.renderFailures.finish() { throw exceeded }
        // A picture repeated where its source has frames: they never reached the compositor (#733).
        if let grid, let exceeded = await HeldPictures.check(grid.repeated, snapshot: snapshot) { throw exceeded }
        writer.endSession(atSourceTime: snapshot.composition.duration)
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw writer.error ?? ProjectError.invalid("Export failed")
        }
        try Task.checkCancellation()
        let attributes = try FileManager.default.attributesOfItem(atPath: destination.partial.path)
        try destination.publish()
        completed = true
        progress(1)
        return ExportReceipt(
            url: url, duration: snapshot.composition.duration.seconds,
            bytes: (attributes[.size] as? NSNumber)?.int64Value ?? 0,
            skippedFrames: snapshot.renderFailures.skippedCount, warnings: snapshot.renderFailures.warnings)
    }
    private static let measurementPCM: [String: any Sendable] = [
        AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2,
        AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false,
        AVLinearPCMIsNonInterleaved: false
    ]

    private func videoPair(
        _ snapshot: CompositionSnapshot, reader: AVAssetReader, writer: AVAssetWriter, settings: ExportSettings?
    ) async throws -> (AVAssetReaderOutput, AVAssetWriterInput) {
        let tracks = try await snapshot.composition.loadTracks(withMediaType: .video)
        // AVFoundation raises an Objective-C exception (which Swift cannot catch) for an empty track list.
        guard !tracks.isEmpty else { throw ProjectError.invalid("Timeline has no video track to export") }
        let video = AVAssetReaderVideoCompositionOutput(
            videoTracks: tracks,
            videoSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
            ])
        video.alwaysCopiesSampleData = false
        video.videoComposition = snapshot.videoComposition
        let size = snapshot.videoComposition.renderSize
        let codec = settings?.preset.videoCodec ?? .h264
        var compression: [String: Any] = [:]
        if codec == .h264 {
            let fps = 1 / snapshot.videoComposition.frameDuration.seconds
            guard fps.isFinite, fps > 0 else { throw ProjectError.invalid("Invalid export frame duration") }
            compression[AVVideoExpectedSourceFrameRateKey] = fps
            compression[AVVideoMaxKeyFrameIntervalDurationKey] = 2.0
            compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
        }
        if let bitRate = settings?.effectiveVideoBitRate {
            compression[AVVideoAverageBitRateKey] = bitRate
        }
        var videoSettings: [String: Any] = [
            AVVideoCodecKey: codec, AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height),
        ]
        if !compression.isEmpty { videoSettings[AVVideoCompressionPropertiesKey] = compression }
        let videoInput = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: videoSettings)
        guard reader.canAdd(video), writer.canAdd(videoInput) else {
            throw ProjectError.invalid("Cannot configure video export")
        }
        reader.add(video)
        writer.add(videoInput)
        return (video, videoInput)
    }

    private func transferSamples(
        _ pairs: [(AVAssetReaderOutput, AVAssetWriterInput)],
        snapshot: CompositionSnapshot, reader: AVAssetReader, writer: AVAssetWriter, limiter: LimiterBox? = nil,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> ConstantFrames? {
        let end = snapshot.composition.duration
        // The video lane's frame grid, returned for the repeated frames it noted.
        let videoGrid = pairs.contains { $0.0 is AVAssetReaderVideoCompositionOutput }
            ? ConstantFrames(end: end, frame: snapshot.videoComposition.frameDuration) : nil
        let lanes = pairs.map { output, input in
            let grid = output is AVAssetReaderVideoCompositionOutput ? videoGrid : nil
            return ExportSampleTransfer.Lane(request: { queue, callback in
                input.requestMediaDataWhenReady(on: queue, using: callback)
            }, ready: { input.isReadyForMoreMediaData }, next: {
                let read = { output.copyNextSampleBuffer() }
                guard let sample = grid?.next(read) ?? (grid == nil ? read() : nil) else { return nil }
                if output is AVAssetReaderAudioMixOutput { limiter?.limiter.process(sample) }
                guard input.append(sample) else {
                    throw writer.error ?? ProjectError.invalid("Cannot write sample")
                }
                return sample.presentationTimeStamp.seconds
            }, finish: {
                if writer.status == .writing { input.markAsFinished() }
            }, name: input.mediaType == .video ? "video" : "audio")
        }
        let transfer = ExportSampleTransfer(lanes: lanes, duration: end.seconds, progress: progress, failure: {
            if reader.status == .failed {
                // AVFoundation reports a compositor failure as a generic "operation stopped"; name the frame instead.
                return snapshot.renderFailures.first ?? reader.error ?? ProjectError.invalid("Cannot read media")
            }
            if reader.status == .cancelled { return CancellationError() }
            if writer.status != .writing { return writer.error ?? ProjectError.invalid("Writer stopped") }
            return nil
        }, release: {
            reader.cancelReading()
            writer.cancelWriting()
        })
        try await transfer.run()
        return videoGrid
    }
}

/// The limiter's state, carried across the audio lane's callbacks (one lane, one queue at a time).
final class LimiterBox: @unchecked Sendable {
    var limiter: PeakLimiter
    init(_ limiter: PeakLimiter) { self.limiter = limiter }
}

/// The composition output sends a picture only when it changes: a held picture (freeze frame, still) is one sample,
/// and a clip with no animation comes at its own rate (24, 25 fps or variable), so the file was variable frame rate
/// with frames missing (#507-1). `next` writes one sample on every frame of the project's grid up to the timeline's
/// end, each the latest picture due by the middle of that frame.
final class ConstantFrames: @unchecked Sendable {
    let end: CMTime
    let frame: CMTime
    /// Grid frames that repeated the previous picture (no new composed sample was due); read once the lane finished.
    private(set) var repeated = IndexSet()
    private var slot = CMTime.zero
    private var index = 0
    private var held: CMSampleBuffer?
    private var upcoming: CMSampleBuffer?
    private var drained = false

    init(end: CMTime, frame: CMTime) {
        self.end = end
        self.frame = frame
    }

    func next(_ read: () -> CMSampleBuffer?) -> CMSampleBuffer? {
        guard slot < end else { return nil }
        let due = slot + CMTimeMultiplyByRatio(frame, multiplier: 1, divisor: 2)
        var fresh = false
        while true {
            if upcoming == nil, !drained {
                upcoming = read()
                drained = upcoming == nil
            }
            guard let sample = upcoming, held == nil || sample.presentationTimeStamp <= due else { break }
            held = sample
            upcoming = nil
            fresh = true
        }
        guard let held else { return nil }
        if !fresh { repeated.insert(index) }
        var timing = CMSampleTimingInfo(duration: frame, presentationTimeStamp: slot, decodeTimeStamp: .invalid)
        var copy: CMSampleBuffer?
        CMSampleBufferCreateCopyWithNewTiming(
            allocator: nil, sampleBuffer: held, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleBufferOut: &copy)
        slot = CMTimeAdd(slot, frame)
        index += 1
        return copy
    }
}
