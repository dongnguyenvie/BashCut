import BashCutAutomation
import BashCutEngine
import BashCutProject
import BashCutServices
import Foundation

/// What was said in each source media, in its own seconds (P0-A2): `media.transcribe` runs `captions.transcribe`
/// once per file and keeps the result by file content; `media.transcript` reads it; `captions.generate` places
/// captions from it; `transcript.words --heard` maps it through the clips.
extension ProjectDocument {
    nonisolated static func transcriptKey(_ url: URL) async throws -> String {
        try SourceTranscript.cacheKey(for: url)
    }

    /// The stored transcript when it is in the content language (any, while the project has none: it then holds the
    /// language heard) and, when `provider` is given, made by it (the provider or its plugin).
    func reusableTranscript(_ mediaID: String, provider: String?) async throws -> SourceTranscript? {
        guard let stored = try await storedTranscript(mediaID), contentLanguage.isEmpty || stored.language == contentLanguage
        else { return nil }
        if let provider, ![stored.provider["provider"], stored.provider["plugin"]].contains(.string(provider)) {
            return nil
        }
        return stored
    }

    /// Transcribes the whole of `mediaID` and keeps the result.
    func transcribeSource(_ mediaID: String, provider: String?) async throws -> SourceTranscript {
        let source = try analysisSource(mediaID)
        let key = try await Self.transcriptKey(source.url)
        let generated = try await transcribe(mediaID, provider: provider)
        // A project without a content language keeps the language the provider heard, so it can be set from it.
        let transcript = SourceTranscript(
            key: key, language: contentLanguage.isEmpty ? generated.language ?? "" : contentLanguage,
            provider: generated.provenance.json,
            transcribedAt: ISO8601DateFormatter().string(from: Date()), phrases: try SubRip.cues(generated.text),
            words: generated.words)
        try ProjectCache.store(transcript, .transcripts, key: key, projectRoot: source.root)
        return transcript
    }

    /// Transcribes the listed media (every video and audio media when nil) one after another, reusing stored
    /// transcripts unless `force`.
    func startMediaTranscribe(
        mediaID: String?, provider: String?, force: Bool, author: Author, arguments: CommandArguments? = nil
    ) async throws -> JSONValue {
        let selected = try mediaID.map { [try analysisSource($0).media] } ?? project.media.filter { !$0.isImage }
        return try await startCapabilityJob("media.transcribe", author: author, arguments: arguments) { document in
            var results: [JSONValue] = []
            for media in selected {
                try Task.checkCancellation()
                var row: [String: JSONValue] = ["media": .string(media.id)]
                do {
                    if !force, let stored = try await document.reusableTranscript(media.id, provider: provider) {
                        row["status"] = .string("reused")
                        row["overview"] = stored.overviewJSON
                    } else {
                        row["overview"] = try await document.transcribeSource(media.id, provider: provider).overviewJSON
                        row["status"] = .string("transcribed")
                    }
                } catch let error where !JobCenter.isCancellation(error) && selected.count > 1 {
                    // One file without speech or missing does not stop the others.
                    row["status"] = .string("failed")
                    row["error"] = .string(error.localizedDescription)
                }
                results.append(.object(row))
            }
            return .object(["media": .array(results)])
        }
    }

    func registerSourceTranscriptCommands() {
        handleAuthored("media.transcribe") { document, arguments, author in
            try await document.startMediaTranscribe(
                mediaID: arguments.optionalString("media"), provider: arguments.optionalString("provider"),
                force: arguments.bool("force"), author: author, arguments: arguments)
        }
    }
}
