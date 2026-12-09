import BashCutAutomation
import BashCutEditor
import BashCutEngine
import BashCutProject
import Foundation

/// The music bed of `plan.cut` (#630): the document renders and measures; `PlanMusicBed` holds the rest.
extension ProjectDocument {
    /// The fixed bed for a `plan.cut` music without `volumeDb` or ducking: the built edit's speech and its music bed
    /// at 0 dB are rendered and measured, and the bed is set `underVoiceDb` under the voice. Without a voice, or when
    /// a measurement fails, the bed keeps the fallback level and the report says why.
    /// A level set by hand on the bed (`handLevel`) stays while the list asks for the same bed, unmeasured.
    func planMusicBed(
        _ music: PlanCut.Music?, built: Project, handLevel: Bool = false
    ) async -> (operations: [EditOperation], report: JSONValue?) {
        guard let music else { return ([], nil) }
        guard music.measuresLevel else { return ([], PlanMusicBed.summary(music)) }
        if handLevel { return ([], PlanMusicBed.handLevelReport(built)) }
        let under = music.underVoiceDb ?? PlanCut.Music.defaultUnderVoiceDb
        var report = PlanMusicBed.fallbackReport(underVoiceDb: under)
        switch PlanMusicBed.unmeasurable(built) {
        case .noBed: return ([], .object(report))
        case .noVoice:
            report["reason"] = .string("no voice in the edit; the bed keeps the fallback level")
            return ([], .object(report))
        case nil: break
        }
        let bedAlone = PlanMusicBed.bedAlone(built)
        let seconds = PlanMusicBed.measureSeconds
        do {
            // Bounded so `plan.apply` answers inside the socket's 30 s even when a render stalls; it then applies
            // with the fallback level instead of failing without a word.
            let (voice, bed) = try await PlanMusicBed.within(seconds) { [self, bedAlone] in
                let voice = try await session.measureRendered(session.stemProject(.speech, of: built), provider: nil).integratedLUFS
                let bed = try await session.measureRendered(session.stemProject(.music, of: bedAlone), provider: nil).integratedLUFS
                return (voice, bed)
            }
            let result = PlanMusicBed.measured(voiceLUFS: voice, musicLUFS: bed, underVoiceDb: under, report: report)
            return (result.operations, .object(result.report))
        } catch is PlanMusicBed.Timeout {
            report["reason"] = .string(
                "measuring took over \(Int(seconds)) s; the bed keeps the fallback level, "
                    + "set music.volumeDb or run audio mix-measure")
            return ([], .object(report))
        } catch {
            report["reason"] = .string("could not measure (\(error.localizedDescription)); the bed keeps the fallback level")
            return ([], .object(report))
        }
    }
}
