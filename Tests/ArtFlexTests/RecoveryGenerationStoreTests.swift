import Foundation
import Testing
@testable import ArtFlex

struct RecoveryGenerationStoreTests {
    @Test
    func firstApplicationRecoveryPublishesWhenRootHasNoDirectoryHint() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let supportRoot = URL(fileURLWithPath: fixture.root.path, isDirectory: true).standardizedFileURL
        let recoveryRoot = supportRoot.appendingPathComponent("Recovery")
            .appendingPathComponent("Documents").appendingPathComponent(UUID().uuidString)
        #expect(!recoveryRoot.hasDirectoryPath)
        let store = RecoveryGenerationStore(root: recoveryRoot)
        try FileManager.default.createDirectory(at: recoveryRoot, withIntermediateDirectories: true)
        let staged = recoveryRoot.appendingPathComponent("Pending-\(UUID().uuidString).artflex", isDirectory: true)
        try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: false)
        try fixture.write(1, to: staged.appendingPathComponent("content"))

        #expect(store.ownsStaging(staged))
        #expect(!store.ownsStaging(fixture.root.appendingPathComponent(staged.lastPathComponent)))
        try store.install(from: staged)
        #expect(store.candidates.map(\.lastPathComponent) == [RecoveryGenerationStore.currentFilename])
        #expect(try Data(contentsOf: store.currentURL.appendingPathComponent("content")) == Data([1]))
        #expect(!FileManager.default.fileExists(atPath: staged.path))
    }

    @Test
    func failedPublishPreservesEveryAcceptedGenerationAcrossRestart() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        try fixture.save(1...9)
        let rejected = try fixture.stage(10)
        #expect(throws: CocoaError.self) {
            try fixture.store.install(from: rejected) { phase in
                if phase == .publish { throw CocoaError(.fileWriteOutOfSpace) }
            }
        }

        // A fresh store must ignore the candidate left by an interrupted save.
        #expect(try fixture.versions() == Array((1...9).reversed()))
        #expect(FileManager.default.fileExists(atPath: rejected.path))
        try fixture.save(11...11)
        #expect(try fixture.versions() == [11, 9, 8, 7, 6, 5, 4, 3, 2])
    }

    @Test
    func interruptedArchivalKeepsPreviousSnapshotVisibleAndSafeFromStagingCleanup() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        try fixture.save(1...2)
        let staged = try fixture.stage(3)
        try fixture.store.install(from: staged) { phase in
            if phase == .archivePrevious { throw CocoaError(.fileWriteNoPermission) }
        }

        // The swap succeeded, but the previous generation still has its staging name.
        #expect(try fixture.versions() == [3, 2, 1])
        let abandoned = try fixture.stage(99)
        let future = Date().addingTimeInterval(PersistenceController.staleRecoveryStagingAge + 60)
        PersistenceController.discardStaleRecoveryStagingProjects(in: fixture.root, now: future)
        #expect(FileManager.default.fileExists(atPath: staged.path))
        #expect(!FileManager.default.fileExists(atPath: abandoned.path))

        // Recovery can find the previous snapshot even if the newly published one is removed.
        try FileManager.default.removeItem(at: fixture.store.currentURL)
        #expect(try fixture.versions() == [2, 1])
        try fixture.save(4...4)
        #expect(try fixture.versions() == [4, 2, 1])
        #expect(!FileManager.default.fileExists(atPath: staged.path))
    }

    @Test
    func failureToPruneDoesNotFailThePublishedSave() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        try fixture.save(1...9)
        try fixture.store.install(from: fixture.stage(10)) { phase in
            if phase == .prune { throw CocoaError(.fileWriteNoPermission) }
        }
        #expect(try fixture.versions() == Array((1...10).reversed()))
        try fixture.save(11...11)
        #expect(try fixture.versions() == Array((3...11).reversed()))
    }

    @Test
    func legacyBackupsStayReadableWhenReplacingFlatRecoveryWithDirectory() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        try fixture.write(3, to: fixture.store.currentURL)
        try fixture.write(2, to: fixture.root.appendingPathComponent("Autosave-1.artflex"))
        try fixture.write(1, to: fixture.root.appendingPathComponent("Autosave-2.artflex"))
        let directory = try fixture.stage(4, asDirectory: true)
        try fixture.store.install(from: directory)
        #expect(try fixture.versions() == [4, 3, 2, 1])

        try fixture.store.discardAll()
        #expect(RecoveryCatalog.candidates(in: fixture.root).isEmpty)
    }

    @Test
    func unsupportedExchangePreservesThePreviousCopyUsingFoundation() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        try fixture.save(1...2)
        try fixture.store.install(from: fixture.stage(3)) { phase in
            if phase == .publish { throw POSIXError(.ENOTSUP) }
        }
        #expect(try fixture.versions() == [3, 2, 1])
    }
}

private struct Fixture {
    let root: URL
    var store: RecoveryGenerationStore { RecoveryGenerationStore(root: root) }

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ArtFlex-RecoveryGenerations-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func write(_ number: Int, to url: URL) throws {
        try Data([UInt8(number)]).write(to: url)
    }

    func stage(_ number: Int, asDirectory: Bool = false) throws -> URL {
        let url = root.appendingPathComponent("Pending-\(UUID().uuidString).artflex", isDirectory: asDirectory)
        if asDirectory {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            try write(number, to: url.appendingPathComponent("content"))
        } else {
            try write(number, to: url)
        }
        return url
    }

    func save(_ numbers: ClosedRange<Int>) throws {
        for number in numbers { try store.install(from: stage(number)) }
    }

    func versions() throws -> [Int] {
        try RecoveryCatalog.candidates(in: root).map { url in
            var isDirectory: ObjCBool = false
            _ = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
            let path = isDirectory.boolValue ? url.appendingPathComponent("content") : url
            return Int(try #require(Data(contentsOf: path).first))
        }
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }
}
