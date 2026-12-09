import BashCutAutomation
import BashCutProject
import BashCutServices
import BashCutSession
import Foundation

/// Source transcripts (P0-A2) run in the session; these forward for the app's own callers.
extension ProjectDocument {
    func reusableTranscript(_ mediaID: String, provider: String?) async throws -> SourceTranscript? {
        try await session.reusableTranscript(mediaID, provider: provider)
    }

    func transcribeSource(_ mediaID: String, provider: String?) async throws -> SourceTranscript {
        try await session.transcribeSource(mediaID, provider: provider)
    }

    func startMediaTranscribe(
        mediaID: String?, provider: String?, force: Bool, author: Author, arguments: CommandArguments? = nil
    ) async throws -> JSONValue {
        try await session.startMediaTranscribe(
            mediaID: mediaID, provider: provider, force: force, author: author, arguments: arguments)
    }

    /// `ProjectSession.startCapabilityTurn`, for library provider jobs.
    func startCapabilityTurn(
        _ request: CapabilityTurn, work: @escaping @MainActor (JobReporter) async throws -> JSONValue,
        finished: @escaping @MainActor (Result<JSONValue, any Error>) -> Void
    ) -> (id: String, queued: Bool) {
        session.startCapabilityTurn(request, work: work, finished: finished)
    }
}
