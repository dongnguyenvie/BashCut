@preconcurrency import AVFoundation
import BashCutProject

/// Allocate both clips and transition holds from the same non-overlapping lanes of each project layer. Only clips of
/// the same file share a lane. Where a composition track goes on from one file to another, AVFoundation gives the
/// compositor no source frame for the new file's first picture (an 8-bit H.264 clip after a 10-bit HLG HEVC clip got
/// none at all), and under load it can stop sending the new file's frames after the first, the picture held to the
/// end without an error (#733). Every file's track is read from the start instead; 200 files export in about 11 s.
struct VideoCompositionLanes {
    private var layers: [String: [(end: Int, source: URL, track: AVMutableCompositionTrack)]] = [:]

    mutating func take(
        layer: String, start: Int, end: Int, source: URL, composition: AVMutableComposition
    ) throws -> AVMutableCompositionTrack {
        var lanes = layers[layer] ?? []
        if let index = lanes.firstIndex(where: { $0.end <= start && $0.source == source }) {
            lanes[index].end = end
            layers[layer] = lanes
            return lanes[index].track
        }
        guard let track = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw ProjectError.invalid("Could not allocate video layer")
        }
        lanes.append((end, source, track))
        layers[layer] = lanes
        return track
    }
}
