import BashCutProject
import Foundation

/// The music bed of `plan.cut` (#630): one fixed level set from the measured voice unless ducking is asked for. The
/// document renders and measures; the reports, the bed-only project and the level patch come from here.
public enum PlanMusicBed {
    /// The bed item a `plan.cut` music entry builds.
    public static let bedID = "plan-music"
    /// How long `plan.apply` waits for the two measurements before keeping the fallback level.
    public static let measureSeconds: TimeInterval = 20

    /// What plan check says about the bed before anything is measured.
    public static func summary(_ music: PlanCut.Music) -> JSONValue {
        if music.ducks {
            return .object([
                "ducking": .bool(true), "duckDb": music.duckDb.map(JSONValue.number) ?? .null,
                "duckMinGapSeconds": .number(music.duckMinGapSeconds ?? MusicDucking.defaultMinGapSeconds),
                "volumeDb": music.volumeDb.map(JSONValue.number) ?? .null,
            ])
        }
        if let volume = music.volumeDb { return .object(["ducking": .bool(false), "volumeDb": .number(volume)]) }
        return .object([
            "ducking": .bool(false), "underVoiceDb": .number(music.underVoiceDb ?? PlanCut.Music.defaultUnderVoiceDb),
            "volumeDb": .string("set on apply from the measured voice"),
        ])
    }

    /// The report when the bed keeps the level set on it by hand, unmeasured.
    public static func handLevelReport(_ built: Project) -> JSONValue {
        let level = built.tracks.flatMap(\.items).first { $0.id == bedID }?["volumeDb"] ?? .null
        return .object(["ducking": .bool(false), "volumeDb": level, "measured": .bool(false), "keptHandLevel": .bool(true)])
    }

    /// The report before measuring: the fallback level, unmeasured.
    public static func fallbackReport(underVoiceDb: Double) -> [String: JSONValue] {
        [
            "ducking": .bool(false), "underVoiceDb": .number(underVoiceDb), "volumeDb": .number(PlanCut.Music.fallbackVolumeDb),
            "measured": .bool(false),
        ]
    }

    /// Why the bed cannot be measured: no bed on the music track, or no voice in the edit to set it under.
    public enum Unmeasurable: Equatable { case noBed, noVoice }

    /// Why the bed of `built` cannot be measured; nil when it has a bed and a voice.
    public static func unmeasurable(_ built: Project) -> Unmeasurable? {
        guard let musicTrack = built.track(role: TrackRole.music), musicTrack.items.contains(where: { $0.id == bedID }) else {
            return .noBed
        }
        return MusicDucking.speechRanges(in: built).isEmpty ? .noVoice : nil
    }

    /// `built` with the bed at 0 dB and every other music item silent, to measure the bed alone.
    public static func bedAlone(_ built: Project) -> Project {
        var bedAlone = built
        for index in bedAlone.tracks.indices where bedAlone.tracks[index].role == TrackRole.music {
            for item in bedAlone.tracks[index].items.indices {
                let isBed = bedAlone.tracks[index].items[item].id == bedID
                bedAlone.tracks[index].items[item]["volumeDb"] = .number(isBed ? 0 : -120)
            }
        }
        return bedAlone
    }

    /// The level edit and report for measured voice and bed loudness; nil when either measured silent.
    public static func measured(
        voiceLUFS voice: Double, musicLUFS bed: Double, underVoiceDb under: Double, report: [String: JSONValue]
    ) -> (operations: [EditOperation], report: [String: JSONValue]) {
        var report = report
        report["voiceLUFS"] = .number((voice * 10).rounded() / 10)
        report["musicLUFS"] = .number((bed * 10).rounded() / 10)
        guard voice > MixMeasure.silenceLUFS, bed > MixMeasure.silenceLUFS else {
            report["reason"] = .string("the voice or the music measured silent; the bed keeps the fallback level")
            return ([], report)
        }
        let volume = MusicDucking.bedVolumeDb(voiceLUFS: voice, musicLUFS: bed, underVoiceDb: under)
        report["volumeDb"] = .number(volume)
        report["measured"] = .bool(true)
        // The measured level is recorded apart, so a later apply tells a level set by hand from it.
        let patch: [String: JSONValue] = ["volumeDb": .number(volume), PlanCut.measuredTag: .number(volume)]
        return ([.setProperties(item: bedID, patch: patch)], report)
    }

    /// Thrown by `within` when the work takes longer than its time.
    public struct Timeout: Error {}

    /// The work's result, or `Timeout` after `seconds`; the work is cancelled.
    public static func within<T: Sendable>(
        _ seconds: TimeInterval, _ work: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await work() }
            group.addTask {
                try await Task.sleep(for: .seconds(seconds))
                throw Timeout()
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw Timeout() }
            return first
        }
    }
}
