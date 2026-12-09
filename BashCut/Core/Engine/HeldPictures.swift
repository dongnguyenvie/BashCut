@preconcurrency import AVFoundation

/// Finds the frames an export repeated because a video layer's source frames never reached the compositor (#733).
///
/// Where nothing animates AVFoundation composes a picture only when a source frame arrives and holds it until the
/// next one, and `ConstantFrames` repeats the held picture on every frame of the grid. A clip whose frames stop
/// decoding (a decoder that fails under load, a damaged run of samples) therefore never reaches the compositor: the
/// export used to finish with its last picture repeated to the end and no warning. Repeats are normal (a 24 fps clip
/// in a 30 fps edit, slow motion, a screen recording that sends frames only when the screen changes), so a run of
/// repeated frames counts only when the file has a sample whose time falls inside it: that picture should have been
/// composed. A layer that stops while another layer keeps moving is not seen here (each composed frame is new); nor
/// is a stale frame inside an animated span, where AVFoundation hands the compositor the last decoded picture.
enum HeldPictures {
    /// Shorter runs are left alone: rounding where source and project frame grids drift apart repeats one frame.
    static let minimumRun = 3

    /// Records each run in `snapshot.renderFailures`; returns the error to fail the export with past its tolerance.
    static func check(_ repeated: IndexSet, snapshot: CompositionSnapshot) async -> RenderFrameError? {
        let frame = snapshot.videoComposition.frameDuration
        guard frame.seconds > 0, !repeated.isEmpty else { return nil }
        let instructions = snapshot.videoComposition.instructions.compactMap { $0 as? FrameInstruction }
        var samples = SampleTables()
        for run in repeated.rangeView where run.count >= minimumRun {
            for instruction in instructions {
                let start = Int((instruction.timeRange.start.seconds / frame.seconds).rounded())
                let span = run.clamped(to: start..<instruction.endFrame)
                guard span.count >= minimumRun else { continue }
                for case .video(let layer) in instruction.layers {
                    guard let source = layer.source, source.heldFrame == nil else { continue }
                    let already = snapshot.renderFailures.skipped.contains {
                        $0.source?.itemID == source.itemID && $0.start < span.upperBound && span.lowerBound < $0.end
                    }
                    guard !already else { continue }
                    // A new picture was due if a sample lands after the middle of the frame before the run (the
                    // repeated picture's latest time) and by the middle of its last frame; a quarter frame of margin
                    // each side absorbs rounding.
                    let window = CMTimeRange(
                        start: time(Double(span.lowerBound) - 0.25, frame),
                        end: time(Double(span.upperBound) - 0.75, frame))
                    guard await samples.hasSample(composition: snapshot.composition, track: layer.trackID, in: window)
                    else { continue }
                    if let exceeded = snapshot.renderFailures.held(span, track: layer.trackID, source: source) {
                        return exceeded
                    }
                }
            }
        }
        return nil
    }

    private static func time(_ frames: Double, _ frame: CMTime) -> CMTime {
        CMTime(seconds: frames * frame.seconds, preferredTimescale: 600_000)
    }

    /// Source tracks opened for sample lookups, kept for the length of one check.
    private struct SampleTables {
        private var tracks: [String: AVAssetTrack?] = [:]

        /// Whether the composition track has a source sample whose time on the timeline falls inside `window`.
        mutating func hasSample(composition: AVComposition, track trackID: CMPersistentTrackID, in window: CMTimeRange) async
            -> Bool
        {
            guard let track = composition.tracks.first(where: { $0.trackID == trackID }) else { return false }
            for segment in track.segments where !segment.isEmpty {
                let mapping = segment.timeMapping
                let overlap = mapping.target.intersection(window)
                guard overlap.duration > .zero, let url = segment.sourceURL else { continue }
                let key = "\(url.path)#\(segment.sourceTrackID)"
                if tracks[key] == nil {
                    do {
                        tracks[key] = .some(try await AVURLAsset(url: url).loadTrack(withTrackID: segment.sourceTrackID))
                    } catch {
                        tracks[key] = .some(nil)  // unreadable source: no samples, remembered for this check
                    }
                }
                guard case .some(.some(let source)) = tracks[key] else { continue }
                // Target time back to source time through the segment's mapping (speed changes scale it).
                let scale = mapping.source.duration.seconds / mapping.target.duration.seconds
                guard scale.isFinite, scale > 0 else { continue }
                func sourceTime(_ target: CMTime) -> CMTime {
                    CMTime(
                        seconds: mapping.source.start.seconds + (target - mapping.target.start).seconds * scale,
                        preferredTimescale: 600_000)
                }
                let lower = max(sourceTime(overlap.start), mapping.source.start)
                let upper = min(sourceTime(overlap.end), mapping.source.end)
                if await Self.sample(in: source, after: lower, through: upper) { return true }
            }
            return false
        }

        /// Whether `track` has a sample presented after `lower` and at or before `upper`.
        private static func sample(in track: AVAssetTrack, after lower: CMTime, through upper: CMTime) async -> Bool {
            guard upper > lower else { return false }
            let canCursor: Bool
            do { canCursor = try await track.load(.canProvideSampleCursors) } catch { return false }
            guard canCursor, let cursor = track.makeSampleCursor(presentationTimeStamp: lower) else { return false }
            // The cursor lands on the sample nearest `lower`, either side: step back to one at or before it, then
            // forward to the first one after it.
            var steps = 0
            while cursor.presentationTimeStamp > lower, steps < 64, cursor.stepInPresentationOrder(byCount: -1) == -1 {
                steps += 1
            }
            steps = 0
            while cursor.presentationTimeStamp <= lower, steps < 1_024 {
                guard cursor.stepInPresentationOrder(byCount: 1) == 1 else { return false }
                steps += 1
            }
            return cursor.presentationTimeStamp > lower && cursor.presentationTimeStamp <= upper
        }
    }
}
