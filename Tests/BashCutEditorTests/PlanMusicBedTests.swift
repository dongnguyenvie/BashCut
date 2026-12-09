import BashCutEditor
import BashCutProject
import Foundation
import Testing

/// The music bed of `plan.cut` (#630, #695): the summary plan check shows, when the bed can be measured, the bed-only
/// project and the level set from the measured loudness.
struct PlanMusicBedTests {
    func music(_ text: String) throws -> PlanCut.Music {
        let list = #"{"clips":[{"media":"m"}],"music":"# + text + "}"
        let spec = try PlanCut.decode(JSONDecoder().decode(JSONValue.self, from: Data(list.utf8)))
        return try #require(spec.music)
    }

    /// A built edit with the bed and one other music item, and voiceover when `voiced`.
    func built(voiced: Bool, bed: Bool = true) -> Project {
        var project = Project(name: "Bed", fps: FrameRate(30, 1))
        let musicIndex = project.tracks.firstIndex { $0.role == TrackRole.music }!
        var items = [Item(id: "sting", media: "s", at: 0, duration: 30)]
        if bed {
            var bed = Item(id: PlanMusicBed.bedID, media: "song", at: 0, duration: 300)
            bed["volumeDb"] = .number(-9)
            items.insert(bed, at: 0)
        }
        project.tracks[musicIndex].items = items
        if voiced {
            let voiceIndex = project.tracks.firstIndex { $0.role == TrackRole.voiceover }!
            project.tracks[voiceIndex].items = [Item(id: "vo", media: "v", at: 0, duration: 90)]
        }
        return project
    }

    @Test("The summary says ducking, a fixed level, or a level set on apply from the voice")
    func summary() throws {
        let ducked = PlanMusicBed.summary(try music(#"{"media":"song","duckDb":-18}"#)).object
        #expect(ducked["ducking"] == .bool(true) && ducked["duckDb"] == .number(-18))
        #expect(ducked["duckMinGapSeconds"] == .number(MusicDucking.defaultMinGapSeconds))
        #expect(PlanMusicBed.summary(try music(#"{"media":"song","volumeDb":-22}"#))
            == .object(["ducking": .bool(false), "volumeDb": .number(-22)]))
        let measured = PlanMusicBed.summary(try music(#"{"media":"song"}"#)).object
        #expect(measured["underVoiceDb"] == .number(PlanCut.Music.defaultUnderVoiceDb))
        #expect(measured["volumeDb"] == .string("set on apply from the measured voice"))
    }

    @Test("A bed needs a voice to be measured; the hand level report keeps the bed's level")
    func measurable() {
        #expect(PlanMusicBed.unmeasurable(built(voiced: true)) == nil)
        #expect(PlanMusicBed.unmeasurable(built(voiced: false)) == .noVoice)
        #expect(PlanMusicBed.unmeasurable(built(voiced: true, bed: false)) == .noBed)
        #expect(PlanMusicBed.handLevelReport(built(voiced: true)).object["volumeDb"] == .number(-9))
        #expect(PlanMusicBed.handLevelReport(built(voiced: true)).object["keptHandLevel"] == .bool(true))
        let report = PlanMusicBed.fallbackReport(underVoiceDb: 16)
        #expect(report["volumeDb"] == .number(PlanCut.Music.fallbackVolumeDb) && report["measured"] == .bool(false))
    }

    @Test("The bed alone plays at 0 dB with every other music item silent")
    func bedAlone() throws {
        let alone = PlanMusicBed.bedAlone(built(voiced: true))
        let items = try #require(alone.track(role: TrackRole.music)).items
        #expect(items.map { $0["volumeDb"] } == [.number(0), .number(-120)])
        #expect(alone.track(role: TrackRole.voiceover)?.items.first?["volumeDb"] == nil)
    }

    @Test("A measured voice and bed set the bed under the voice and record the level; silence keeps the fallback")
    func measured() {
        let report = PlanMusicBed.fallbackReport(underVoiceDb: 16)
        let set = PlanMusicBed.measured(voiceLUFS: -18.04, musicLUFS: -10, underVoiceDb: 16, report: report)
        #expect(set.report["volumeDb"] == .number(-24) && set.report["measured"] == .bool(true))
        #expect(set.report["voiceLUFS"] == .number(-18))
        guard case .setProperties(let item, let patch)? = set.operations.first else {
            Issue.record("expected a level edit on the bed")
            return
        }
        #expect(item == PlanMusicBed.bedID && patch[PlanCut.measuredTag] == .number(-24))
        let silent = PlanMusicBed.measured(voiceLUFS: -200, musicLUFS: -10, underVoiceDb: 16, report: report)
        #expect(silent.operations.isEmpty && silent.report["measured"] == .bool(false))
        #expect(silent.report["reason"]?.string?.hasPrefix("the voice or the music measured silent") == true)
    }

    @Test("Within returns the work's result in time and throws Timeout when it stalls")
    func within() async throws {
        #expect(try await PlanMusicBed.within(5) { 7 } == 7)
        await #expect(throws: PlanMusicBed.Timeout.self) {
            try await PlanMusicBed.within(0.05) {
                try await Task.sleep(for: .seconds(30))
                return 1
            }
        }
    }
}
