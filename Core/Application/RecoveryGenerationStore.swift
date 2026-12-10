import Darwin
import Foundation
import os

/// Keeps each accepted recovery package independent while preserving the traditional
/// Autosave.artflex path for older versions of the application.
struct RecoveryGenerationStore {
    private struct FileIdentity: Codable, Equatable {
        let device: dev_t
        let inode: ino_t
    }

    private struct Publication: Codable {
        let stagingName: String
        let previous: FileIdentity
        let backupNumber: UInt64
    }

    enum Phase: Equatable {
        case publish
        case archivePrevious
        case prune
    }

    static let currentFilename = "Autosave.artflex"
    private static let backupPrefix = "Autosave-Archive-"
    private static let logger = Logger(subsystem: "com.vladchen.artflex", category: "Recovery")

    let root: URL
    private let fileManager = FileManager.default
    private var journalURL: URL { root.appendingPathComponent(".Recovery-publication.json") }
    var currentURL: URL { root.appendingPathComponent(Self.currentFilename, isDirectory: true) }

    func ownsStaging(_ url: URL) -> Bool {
        let path = url.standardizedFileURL
        return path.deletingLastPathComponent().path == root.standardizedFileURL.path
            && Self.isStagingName(path.lastPathComponent)
    }

    var candidates: [URL] {
        [currentURL].filter { (try? identity(at: $0)) != nil } + backupCandidates
    }

    private var backupCandidates: [URL] {
        let numbered = (1...PersistenceController.recoveryBackupGenerationCount).map {
            root.appendingPathComponent("Autosave-\($0).artflex")
        }
        return [protectedStagingURL].compactMap { $0 } + archivedGenerations.map(\.url)
            + numbered.filter { (try? identity(at: $0)) != nil }
    }

    /// An exchange leaves the previous accepted package at the staging path.
    /// Before an exchange that path still holds the candidate, which is invisible.
    var protectedStagingURL: URL? {
        guard let publication = readPublication() else { return nil }
        let staging = root.appendingPathComponent(publication.stagingName)
        return (try? identity(at: staging)) == publication.previous ? staging : nil
    }

    func install(
        from staging: URL,
        before: (Phase) throws -> Void = { _ in }
    ) throws {
        guard ownsStaging(staging), try identity(at: staging) != nil else {
            throw PersistenceError.invalidProject("自动恢复暂存路径无效")
        }
        try finishPublication()
        guard let previous = try identity(at: currentURL) else {
            try before(.publish)
            try fileManager.moveItem(at: staging, to: currentURL)
            finishAcceptedSave(before: before)
            return
        }

        let (number, overflow) = (archivedGenerations.first?.number ?? 0).addingReportingOverflow(1)
        guard !overflow else { throw PersistenceError.invalidProject("自动恢复版本编号无效") }
        let publication = Publication(stagingName: staging.lastPathComponent, previous: previous, backupNumber: number)
        try writePublication(publication)

        do {
            try before(.publish)
            try exchange(staging, currentURL)
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain
            && (error.code == Int(ENOTSUP) || error.code == Int(EOPNOTSUPP)) {
            // Some volumes cannot exchange two items. Preserve a complete copy
            // first, then use Foundation replacement. A failure keeps this copy.
            try fileManager.removeItem(at: journalURL)
            let backup = backupURL(number)
            let temporary = root.appendingPathComponent("Pending-\(UUID().uuidString).artflex")
            defer { try? fileManager.removeItem(at: temporary) }
            try fileManager.copyItem(at: currentURL, to: temporary)
            try fileManager.moveItem(at: temporary, to: backup)
            try synchronizeDirectory()
            _ = try fileManager.replaceItemAt(currentURL, withItemAt: staging, options: [.usingNewMetadataOnly])
        }

        finishAcceptedSave(before: before)
    }

    // Cleanup can be retried without reporting an unsuccessful save or losing
    // the prior generation once the new snapshot has been accepted.
    private func finishAcceptedSave(before: (Phase) throws -> Void) {
        do {
            try synchronizeDirectory()
            try before(.archivePrevious)
            try finishPublication()
            try before(.prune)
            for obsolete in backupCandidates.dropFirst(PersistenceController.recoveryBackupGenerationCount) {
                try fileManager.removeItem(at: obsolete)
            }
        } catch {
            Self.logger.error("Recovery snapshot published. Deferred history cleanup: \(error.localizedDescription, privacy: .private)")
        }
    }

    func discardAll() throws {
        for candidate in candidates {
            try fileManager.removeItem(at: candidate)
        }
        if readPublication() != nil { try fileManager.removeItem(at: journalURL) }
    }

    private func finishPublication() throws {
        guard let publication = readPublication() else { return }
        let staging = root.appendingPathComponent(publication.stagingName)
        if try identity(at: staging) == publication.previous {
            try fileManager.moveItem(at: staging, to: backupURL(publication.backupNumber))
            try synchronizeDirectory()
        }
        try fileManager.removeItem(at: journalURL)
    }

    private func writePublication(_ publication: Publication) throws {
        try JSONEncoder().encode(publication).write(to: journalURL, options: .atomic)
        let journal = try FileHandle(forUpdating: journalURL)
        defer { try? journal.close() }
        try journal.synchronize()
        try synchronizeDirectory()
    }

    private func synchronizeDirectory() throws {
        try root.withUnsafeFileSystemRepresentation { path in
            guard let path else { throw CocoaError(.fileWriteInvalidFileName) }
            let descriptor = open(path, O_RDONLY | O_DIRECTORY)
            guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            defer { _ = close(descriptor) }
            if fsync(descriptor) != 0 {
                let code = errno
                // Filesystems that cannot sync directory entries still preserve
                // the namespace ordering for ordinary process interruptions.
                guard code == EINVAL || code == ENOTSUP else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
                }
            } else if fcntl(descriptor, F_FULLFSYNC) != 0 {
                let code = errno
                guard code == EINVAL || code == ENOTSUP || code == ENOTTY else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
                }
            }
        }
    }

    private func readPublication() -> Publication? {
        guard let values = try? journalURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, size > 0, size <= 4_096,
              let bytes = try? Data(contentsOf: journalURL),
              let publication = try? JSONDecoder().decode(Publication.self, from: bytes),
              Self.isStagingName(publication.stagingName),
              publication.backupNumber > 0 else { return nil }
        return publication
    }

    private static func isStagingName(_ name: String) -> Bool {
        let prefix = "Pending-"
        let suffix = ".artflex"
        return name.hasPrefix(prefix) && name.hasSuffix(suffix)
            && UUID(uuidString: String(name.dropFirst(prefix.count).dropLast(suffix.count))) != nil
    }

    private var archivedGenerations: [(number: UInt64, url: URL)] {
        ((try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [])
            .compactMap { url -> (UInt64, URL)? in
                let name = url.deletingPathExtension().lastPathComponent
                let number = name.dropFirst(Self.backupPrefix.count)
                guard url.pathExtension == "artflex", name.hasPrefix(Self.backupPrefix),
                      let sequence = UInt64(number), sequence > 0, String(sequence) == number,
                      (try? identity(at: url)) != nil else { return nil }
                return (sequence, url)
            }.sorted { $0.0 > $1.0 }
    }

    private func backupURL(_ number: UInt64) -> URL {
        root.appendingPathComponent("\(Self.backupPrefix)\(number).artflex")
    }

    private func identity(at url: URL) throws -> FileIdentity? {
        try url.withUnsafeFileSystemRepresentation { path in
            guard let path else { throw CocoaError(.fileReadInvalidFileName) }
            var info = stat()
            guard lstat(path, &info) == 0 else {
                let code = errno
                if code == ENOENT { return nil }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
            }
            let type = info.st_mode & S_IFMT
            guard type == S_IFREG || type == S_IFDIR else {
                throw PersistenceError.invalidProject("自动恢复副本路径无效")
            }
            return FileIdentity(device: info.st_dev, inode: info.st_ino)
        }
    }

    private func exchange(_ staging: URL, _ current: URL) throws {
        try staging.withUnsafeFileSystemRepresentation { source in
            try current.withUnsafeFileSystemRepresentation { destination in
                guard let source, let destination else { throw CocoaError(.fileWriteInvalidFileName) }
                if renamex_np(source, destination, UInt32(RENAME_SWAP)) != 0 {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
            }
        }
    }
}
