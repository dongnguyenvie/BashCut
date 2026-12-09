import AVFoundation
import BashCutAutomation
import BashCutEditor
import BashCutEngine
import BashCutServices
import BashCutProject
import Foundation

/// Voiceover lines in `plan.cut`: the take each line plays (a path, or the kept take of the same text that said it
/// best), as media the build can add, with the words heard in it for captions and graphic timing.
extension ProjectDocument {
    /// Each line's take: the given path, else the best kept take of its text; nil entries are reported by plan check.
    func planLineTakes(_ spec: PlanCut.Spec) async -> [String: PlanCut.LineTake] {
        guard !spec.voiceover.isEmpty, let root = fileURL?.deletingLastPathComponent() else { return [:] }
        var takes: [String: PlanCut.LineTake] = [:]
        for line in spec.voiceover {
            let candidates: [(url: URL, sidecar: JSONValue)]
            if let path = line.take {
                let url = (path.hasPrefix("/") ? URL(fileURLWithPath: path) : root.appendingPathComponent(path)).standardizedFileURL
                let sidecar = (try? Data(contentsOf: url.appendingPathExtension("json")))
                    .flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) } ?? .null
                candidates = FileManager.default.fileExists(atPath: url.path) ? [(url, sidecar)] : []
            } else {
                candidates = PlanVoiceLines.keptTakes(saying: line.text, root: root)
            }
            guard let (url, sidecar) = candidates.first, let take = await lineTake(url, sidecar: sidecar, root: root)
            else { continue }
            takes[line.id] = take
        }
        return takes
    }

    /// The take as media (the project's own when it already plays that file), its voice facts and heard words.
    func lineTake(_ url: URL, sidecar: JSONValue, root: URL) async -> PlanCut.LineTake? {
        let path = Self.relativePath(url, root: root)
        let voice = sidecar.object["voice"]?.object ?? [:]
        let words = PlanVoiceLines.storedWords(url, root: root)
        let facts = PlanVoiceLines.takeFacts(sidecar, hasWords: !words.isEmpty)
        if let media = project.media.first(where: { $0.fields["path"]?.string == path }) {
            return PlanCut.LineTake(media: media, voice: voice, words: words, facts: facts)
        }
        guard let duration = try? await AVURLAsset(url: url).load(.duration).seconds, duration > 0 else { return nil }
        let frames = Int((duration * project.fps.value).rounded(.down))
        guard frames > 0 else { return nil }
        let media = PlanVoiceLines.takeMedia(path: path, frames: frames, sidecar: sidecar, fps: project.fps)
        return PlanCut.LineTake(media: media, voice: voice, words: words, facts: facts)
    }
}

/// `voice.lines`: every line voiced, kept and checked in one job.
extension ProjectDocument {
    func registerVoiceLineCommands() {
        handleAuthored("voice.lines") { document, arguments, author in
            let request = try PlanVoiceLines.Request(arguments, project: document.project)
            return try await document.startCapabilityJob("voice.lines", author: author, arguments: arguments) { document in
                try await document.voiceLines(request)
            }
        }
    }

    func voiceLines(_ request: PlanVoiceLines.Request) async throws -> JSONValue {
        guard let root = fileURL?.deletingLastPathComponent() else { throw RPCFailure(-32602, "Open a saved project first") }
        var rows: [JSONValue] = []
        for line in request.lines {
            try Task.checkCancellation()
            var row: [String: JSONValue] = ["id": .string(line.id)]
            let kept = PlanVoiceLines.keptTakes(saying: line.text, root: root)
            if !request.force, let best = kept.first, PlanVoiceLines.passes(best.sidecar, minimum: request.minimum) {
                row["status"] = .string("kept")
                row["best"] = PlanVoiceLines.bestJSON(best.url, sidecar: best.sidecar, root: root)
                rows.append(.object(row))
                continue
            }
            var made = 0
            do {
                for _ in 0...request.retries {
                    made += try await voiceLine(line.text, request: request, root: root)
                    if let best = PlanVoiceLines.keptTakes(saying: line.text, root: root).first,
                        PlanVoiceLines.passes(best.sidecar, minimum: request.minimum)
                    {
                        break
                    }
                }
                row["status"] = .string("made")
            } catch let error where !JobCenter.isCancellation(error) {
                row["status"] = .string("failed")
                row["error"] = .string(error.localizedDescription)
            }
            row["takes"] = .integer(made)
            if let best = PlanVoiceLines.keptTakes(saying: line.text, root: root).first {
                row["best"] = PlanVoiceLines.bestJSON(best.url, sidecar: best.sidecar, root: root)
                if let unmatched = best.sidecar.object["check"]?.object["unmatched"], unmatched != .array([]) {
                    row["unmatched"] = unmatched
                }
                if let minimum = request.minimum { row["passed"] = .bool(PlanVoiceLines.passes(best.sidecar, minimum: minimum)) }
            }
            rows.append(.object(row))
        }
        return .object(["lines": .array(rows)])
    }

    /// Synthesizes, keeps and checks one try of a line; returns how many takes were made.
    func voiceLine(_ text: String, request: PlanVoiceLines.Request, root: URL) async throws -> Int {
        let takes = try await generateVoiceTakes(
            text: text, count: request.takes, provider: request.provider, cloneConsent: request.cloneConsent)
        let (unit, facts) = await measureTakes(takes, text: text)
        let listed = takesJSON(takes, facts: facts, unit: unit)
        for (take, measured) in zip(takes, listed) {
            let voice = voiceFacts(take, text: text)
            let file = VoiceTakeFile(take.asset, voice: voice)
            try file.write(voice: voice)
            var check: [String: JSONValue] = [
                "seconds": measured.object["seconds"] ?? .null, "unitsPerSecond": measured.object["unitsPerSecond"] ?? .null,
            ]
            if let heard = try? await transcribeFile(take.asset.url, root: root) {
                let result = TextAlignment.align(text, to: heard)
                check["similarity"] = .number((result.similarity * 1_000).rounded() / 1_000)
                check["unmatched"] = TextAlignment.unmatchedJSON(result)
            }
            try PlanVoiceLines.addCheck(check, to: file.sidecar)
        }
        return takes.count
    }

    /// Transcribes a file outside the project's media and keeps the transcript by its content, so a take placed
    /// later finds it like any media's.
    func transcribeFile(_ url: URL, root: URL) async throws -> [CaptionWords.Timed] {
        let key = try SourceTranscript.cacheKey(for: url)
        let generated = try await plugins.running("captions.transcribe") {
            try await plugins.service.transcribe(
                mediaURL: url, language: contentLanguage,
                preferredProvider: project.preferredProvider(for: "captions.transcribe"), projectRoot: root,
                outputRoot: root.appendingPathComponent("subtitles/generated", isDirectory: true))
        }
        let transcript = SourceTranscript(
            key: key, language: contentLanguage, provider: generated.provenance.json,
            transcribedAt: ISO8601DateFormatter().string(from: Date()), phrases: try SubRip.cues(generated.text),
            words: generated.words)
        try ProjectCache.store(transcript, .transcripts, key: key, projectRoot: root)
        return transcript.words.filter { $0.event == nil }
    }
}
