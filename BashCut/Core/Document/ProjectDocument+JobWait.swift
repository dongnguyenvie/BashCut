import BashCutProject
import Foundation

/// `jobs.wait` lives in the session (`SessionJobWait`); these forward to it.
extension ProjectDocument {
    func waitForJob(_ id: String, seconds: Int) async throws -> JSONValue {
        try await session.waitForJob(id, seconds: seconds)
    }

    func waitForJobDone(_ id: String, seconds: Int) async throws -> JSONValue {
        try await session.waitForJobDone(id, seconds: seconds)
    }

    func waitForJobs(_ ids: [String], seconds: Int) async throws -> JSONValue {
        try await session.waitForJobs(ids, seconds: seconds)
    }
}
