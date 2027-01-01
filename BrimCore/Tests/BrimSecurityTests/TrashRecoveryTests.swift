import BrimCore
@testable import BrimOps
import BrimProtocol
@testable import BrimService
import Foundation
import Testing

struct TrashRecoveryTests {
    @Test(arguments: [false, true])
    func failedTrashMovePreservesBothFiles(destinationOccupied: Bool) throws {
        let fixture = try TrashFixture()
        defer { fixture.cleanUp() }
        let file = try fixture.file("Settings")
        let fingerprint = try fixture.fingerprint(file)
        var staged: URL?
        defer {
            if let staged, destinationOccupied {
                try? FileManager.default.removeItem(at: staged)
                _ = rmdir(staged.deletingLastPathComponent().path)
            }
        }
        do {
            _ = try SafeOps.trashItem(at: file, expectedDev: fingerprint.dev, expectedIno: fingerprint.ino) { url in
                staged = url
                if destinationOccupied {
                    try Data("New".utf8).write(to: file)
                }
                throw CocoaError(.fileWriteNoPermission)
            }
            Issue.record("The failed move was reported as complete.")
        } catch let SafeOpsError.recoveryNeeded(path) {
            #expect(destinationOccupied)
            #expect(path == staged?.path)
            #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Data("Settings".utf8))
        } catch is CocoaError {
            #expect(destinationOccupied == false)
        }
        #expect(try Data(contentsOf: file) == Data((destinationOccupied ? "New" : "Settings").utf8))
    }

    @Test func replacedTrashItemCannotBeRestoredOrDeleted() async throws {
        let fixture = try TrashFixture()
        defer { fixture.cleanUp() }
        let files = try [fixture.file("First"), fixture.file("Second")]
        let (plan, saved) = try await fixture.remove(files)
        let original = try #require(saved.last)
        try FileManager.default.moveItem(at: original, to: fixture.base.appendingPathComponent("Old"))
        try Data("Other".utf8).write(to: original)
        #expect(try await fixture.service.recoverableItems().isEmpty)
        await #expect(throws: SafeOpsError.self) { try await fixture.service.undo(planId: plan.planId) }
        await #expect(throws: SafeOpsError.self) { try await fixture.service.deleteFromTrash(planId: plan.planId) }
        #expect(try Data(contentsOf: original) == Data("Other".utf8))
        #expect(saved.allSatisfy { PathObservation.observe($0.path).isPresent })
        #expect(files.allSatisfy { PathObservation.observe($0.path).isAbsent })
    }

    @Test func occupiedDestinationStopsRestoreBeforeAnyFilesMove() async throws {
        let fixture = try TrashFixture()
        defer { fixture.cleanUp() }
        let files = try [fixture.file("First"), fixture.file("Second")]
        let (plan, saved) = try await fixture.remove(files)
        let occupied = try #require(plan.undoOrderedSteps.last)
        try Data("New".utf8).write(to: URL(fileURLWithPath: occupied.target))
        await #expect(throws: (any Error).self) { try await fixture.service.undo(planId: plan.planId) }
        #expect(saved.allSatisfy { PathObservation.observe($0.path).isPresent })
        try FileManager.default.removeItem(atPath: occupied.target)
        try await fixture.service.undo(planId: plan.planId)
        #expect(files.allSatisfy { PathObservation.observe($0.path).isPresent })
    }
}

private struct TrashFixture {
    let base: URL
    let root: FileSystemRoot
    let service: BrimService

    init() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        root = FileSystemRoot(rootURL: base.appendingPathComponent("Root"), userName: "tester")
        service = BrimService(root: root, brimAppURL: base.appendingPathComponent("Brim.app"),
                              planStoreDirectory: base.appendingPathComponent("Plans"),
                              journalStoreDirectory: base.appendingPathComponent("Journals"))
        try FileManager.default.createDirectory(at: root.url(for: .userApplicationSupport),
                                                withIntermediateDirectories: true)
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: base)
    }

    func file(_ name: String) throws -> URL {
        let file = root.url(for: .userApplicationSupport).appendingPathComponent(name)
        try Data(name.utf8).write(to: file)
        return file
    }

    func fingerprint(_ file: URL) throws -> TargetFingerprint {
        var info = stat()
        try #require(lstat(file.path, &info) == 0)
        return TargetFingerprint(dev: info.st_dev, ino: info.st_ino, mtime: Date())
    }

    func remove(_ files: [URL]) async throws -> (Plan, [URL]) {
        let intent = PlanIntent(type: .uninstall, subjectIdentity: Identity(name: "Fixture"), specificTargets: files)
        let plan = try await service.plan(intent: intent)
        try await service.approveAndApply(planId: plan.planId, requesterIdentity: intent.requesterIdentity)
        let entry = try await service.journalStore.load(planId: plan.planId)
        let journal = try #require(entry)
        let saved = plan.steps.compactMap { journal.stepTrashedURLs?[$0.index] }
        try #require(saved.count == files.count)
        return (plan, saved)
    }
}
