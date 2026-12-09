import BashCutProject
import Foundation
import Testing

@testable import BashCutStorage

struct ProjectLockTests {
    private func projectFile() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("bashcut-lock-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(ProjectStorage.projectFileName)
        try Project(name: "Lock").data().write(to: file)
        return file
    }

    @Test("A second session on a locked project fails at once and learns who holds it")
    func secondHolderFails() throws {
        let file = try projectFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let lock = try ProjectStorage.lock(file, holder: ProjectLockHolder(host: .headless, pid: 4242))
        #expect(lock.isHeld)
        #expect(lock.file == file.deletingLastPathComponent().appendingPathComponent(".bashcut/session.lock"))
        guard case .held(let seen) = ProjectLocks.probe(file) else { Issue.record("The lock must be held"); return }
        #expect(seen?.host == .headless && seen?.pid == 4242 && seen?.state == .open)
        do {
            _ = try ProjectStorage.lock(file, holder: ProjectLockHolder(host: .app))
            Issue.record("A second lock must fail")
        } catch let error as ProjectLockedError {
            #expect(error.holder?.host == .headless)
            #expect(error.holder?.pid == 4242)
            #expect(error.localizedDescription.contains("headless BashCut session (pid 4242)"))
        }
        lock.update(.finishingExports)
        guard case .held(let finishing) = ProjectLocks.probe(file) else { Issue.record("The lock must be held"); return }
        #expect(finishing?.state == .finishingExports)
        lock.release()
    }

    @Test("Releasing frees the project; the lock file stays and nothing stale blocks the next session")
    func releaseFrees() throws {
        let file = try projectFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        #expect(ProjectLocks.probe(file) == .free)
        let first = try ProjectStorage.lock(file, holder: ProjectLockHolder(host: .app))
        first.release()
        #expect(!first.isHeld)
        #expect(FileManager.default.fileExists(atPath: first.file.path))
        #expect(ProjectLocks.probe(file) == .free)
        let second = try ProjectStorage.lock(file, holder: ProjectLockHolder(host: .headless))
        #expect(second.isHeld)
        second.release()
    }
}
