@preconcurrency import AVFoundation
import BashCutProject
import BashCutTestSupport
import Foundation
import Testing

@testable import BashCutEngine

/// Heavy engine work stays off the main actor under NonisolatedNonsendingByDefault (#701): each call starts on the
/// main actor, and the `@concurrent` functions' debug check (`OffMainActor.check`) traps if they ran there.
@MainActor
struct OffMainActorTests {
    @Test("Media analysis, stills, capture facts and QC called from the main actor run off it")
    func heavyWorkLeavesMainActor() async throws {
        let video = try await TestFixtures.requireVideo()
        let asset = AVURLAsset(url: video)
        _ = try await MediaAnalyzer.sound(asset)
        _ = try await MediaAnalyzer.frames([0], asset: asset, fps: FrameRate(30, 1))
        _ = try await RenderDrift.envelope(asset, mix: nil)
        _ = try await DeliveredQC.blackRanges(asset, duration: 1)
        _ = try await MediaCapture.movie(video, key: "off-main")
        let root = try TestFixtures.temporaryDirectory("off-main")
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await StillImageMovie.blank(root: root)
    }
}
