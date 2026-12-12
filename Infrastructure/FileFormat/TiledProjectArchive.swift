import Foundation
import Metal

struct TiledProjectBaseline: Sendable {
    let generation: UUID
    var revision: ProjectFileRevision? = nil
    let journals: [LayerResourceKey: LayerChangeJournal]
}

struct TiledProjectWrite: Sendable {
    let baseline: TiledProjectBaseline
    let statistics: ProjectTileWriteStatistics
}

struct ProjectTileWriteStatistics: Equatable, Sendable {
    let pixelBytesRead: Int
    let compressedPixelBytesWritten: Int
    let changedTileCount: Int
}

/// Full, portable projects. The on-disk manifest and pixel validation are shared with recovery,
/// but each formal save is a standalone regular file with no external tile or journal dependency.
enum TiledProjectArchive {
    private struct Header: Codable {
        let generation: UUID
        let metadataBytes: Int
        let manifestDigest: String
    }

    private static let chunkSize = 1024 * 1024

    static func prefers(_ size: CanvasSize) -> Bool {
        ApplicationResourceLedger.multiply(size.width, size.height) >= 2048 * 2048
    }

    private static func temporary<T>(_ body: (URL) throws -> T) throws -> T {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ArtFlex-Tiles-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        return try body(directory)
    }

    private static func index(_ database: ProjectTileDatabase, limits: ProjectArchiveReadLimits) throws -> (Header, IncrementalRecoveryManifest) {
        let header = try JSONDecoder().decode(Header.self, from: database.read("header", maximum: 4096))
        let bytes = try database.read("manifest", maximum: limits.maximumManifestBytes)
        guard ProjectReferenceImageHash.sha256Hex(bytes) == header.manifestDigest,
              header.metadataBytes > 0, header.metadataBytes - 32 * 1024 * 1024 <= limits.maximumTotalUncompressedBytes else {
            throw PersistenceError.invalidProject("分块工程清单或元数据长度不符")
        }
        let manifest = try JSONDecoder().decode(IncrementalRecoveryManifest.self, from: bytes)
        try IncrementalRecoveryArchive.validate(manifest, limits: limits)
        return (header, manifest)
    }

    private static func withMetadata<T>(database: ProjectTileDatabase, header: Header, limits: ProjectArchiveReadLimits,
                                        context: ProjectReadContext?, _ body: (URL) throws -> T) throws -> T {
        try temporary { directory in
            let file = directory.appendingPathComponent("metadata.aar")
            guard FileManager.default.createFile(atPath: file.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
            let handle = try FileHandle(forWritingTo: file)
            do {
                for offset in stride(from: 0, to: header.metadataBytes, by: chunkSize) {
                    try context?.check()
                    let expected = min(chunkSize, header.metadataBytes - offset)
                    let data = try database.read("m/\(offset)", maximum: expected)
                    guard data.count == expected else { throw CocoaError(.fileReadCorruptFile) }
                    try handle.write(contentsOf: data)
                }
                try handle.close()
            } catch { try? handle.close(); throw error }
            return try ProjectArchiveFlatContainer().withExtractedPackage(from: file, limits: limits, context: context, body)
        }
    }

    static func inspect(at url: URL, limits: ProjectArchiveReadLimits, context: ProjectReadContext?) throws -> ProjectOpenInspection {
        let database = try ProjectTileDatabase(url, writing: false)
        let (header, manifest) = try index(database, limits: limits)
        return try withMetadata(database: database, header: header, limits: limits, context: context) { directory in
            let reader = ProjectArchiveV2Reader(limits: limits, context: context)
            return try IncrementalRecoveryArchive.inspect(metadata: reader.inspect(from: directory), manifest: manifest, limits: limits)
        }
    }

    static func read(at url: URL, limits: ProjectArchiveReadLimits, context: ProjectReadContext,
                     preflight: (ProjectOpenInspection) throws -> Void,
                     consumeLayer: ((LayerHistorySnapshot, CanvasSize) throws -> Void)?) throws -> (ProjectArchivePayload, UUID) {
        let database = try ProjectTileDatabase(url, writing: false)
        let (header, manifest) = try index(database, limits: limits)
        var payload = try withMetadata(database: database, header: header, limits: limits, context: context) { directory in
            let reader = ProjectArchiveV2Reader(limits: limits, context: context)
            context.preview(try? reader.previewData(from: directory))
            try preflight(IncrementalRecoveryArchive.inspect(metadata: reader.inspect(from: directory), manifest: manifest, limits: limits))
            return try reader.read(from: directory)
        }
        payload.package.layerSnapshots = try IncrementalRecoveryArchive.assemble(manifest, context: context, consumeLayer: consumeLayer) { tile in
            try IncrementalRecoveryArchive.decode(tile, stored: database.read(tile.sha256, maximum: tile.storedBytes))
        }
        return (payload, header.generation)
    }

    static func write(capture: FrozenProjectCapture, previewPNG: Data?, serializer: LayerTextureSerializer,
                      to url: URL, limits: ProjectArchiveReadLimits, expectedRevision: ProjectFileRevision?,
                      context: ProjectReadContext?) throws -> TiledProjectWrite {
        let fm = FileManager.default
        let parent = url.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let stage = parent.appendingPathComponent(".artflex-" + UUID().uuidString + ".tmp")
        defer { try? fm.removeItem(at: stage) }
        let original = try ProjectFileRevision.read(url)
        try expectedRevision?.verify(at: url)
        var previous: (Header, IncrementalRecoveryManifest)?
        if let base = capture.tiledBaseline, base.revision == original, ProjectTileDatabase.recognizes(url) {
            let checked = try index(ProjectTileDatabase(url, writing: false), limits: limits)
            if checked.0.generation == base.generation,
               checked.1.canvasSize == capture.workspace.document.canvasSize,
               checked.1.documentID == capture.workspace.document.metadata.drawingStatsID {
                try ProjectFileAccess.cloneOrCopy(from: url, to: stage)
                previous = checked
            }
        }
        let result = try writeStaging(capture, previewPNG: previewPNG, serializer: serializer, previous: previous,
                                      url: stage, limits: limits, context: context)
        try context?.check()
        context?.report(.committing)
        try original.verify(at: url)
        if original.entries.isEmpty { try fm.moveItem(at: stage, to: url) }
        else { _ = try fm.replaceItemAt(url, withItemAt: stage) }
        return result
    }

    private static func writeStaging(_ capture: FrozenProjectCapture, previewPNG: Data?, serializer: LayerTextureSerializer,
                                     previous: (Header, IncrementalRecoveryManifest)?, url: URL,
                                     limits: ProjectArchiveReadLimits, context: ProjectReadContext?) throws -> TiledProjectWrite {
        let database = try ProjectTileDatabase(url, writing: true, creating: previous == nil)
        try database.execute("BEGIN IMMEDIATE")
        let document = capture.workspace.document
        guard let grid = TileGrid(canvasSize: document.canvasSize) else { throw CocoaError(.fileWriteUnknown) }
        let allRegions = grid.intersections(with: grid.canvasBounds).map(\.canvasRegion)
        let old = Dictionary(uniqueKeysWithValues: (previous?.1.resources ?? []).map { ($0.key, $0) })
        let oldHashes = Set(old.values.flatMap { $0.tiles.map(\.sha256) })
        var encoder = ProjectTileEncoder(existing: { hash in
            try oldHashes.contains(hash) ? database.read(hash, maximum: limits.maximumStoredAssetBytes) : nil
        }) { tile, compressed in
            try database.put(tile.sha256, compressed)
            let stored = try database.read(tile.sha256, maximum: limits.maximumStoredAssetBytes)
            _ = try IncrementalRecoveryArchive.decode(tile, stored: stored)
        }
        let audit = PerformanceAuditStore.shared
        let recording = audit.isRecordingEnabled
        var readbackNS: UInt64 = 0
        var manifest = IncrementalRecoveryManifest(canvasSize: document.canvasSize, documentID: document.metadata.drawingStatsID, resources: [])
        var placeholders: [LayerHistorySnapshot] = []
        var bytesRead = 0, count = 0
        for (index, resource) in capture.layerResources.enumerated() {
            try context?.check()
            context?.report(.materializing, completed: index, total: capture.layerResources.count)
            let key = LayerResourceKey(layerID: resource.layer.id, kind: resource.resourceKind)
            let texture = resource.texture
            let encoding = CanvasPixelEncoding(metalPixelFormat: texture.pixelFormat)
            guard texture.width == grid.canvasSize.width, texture.height == grid.canvasSize.height,
                  let journal = capture.tileJournals[key] else { throw PersistenceError.invalidProject("保存图层尺寸或变更记录不符") }
            let prior = old[key].flatMap { $0.encoding == encoding ? $0 : nil }
            let saved = prior == nil ? nil : capture.tiledBaseline?.journals[key]
            let changes = journal.changedRegions(comparedTo: saved, canvasSize: document.canvasSize)
            count += changes.count
            var tiles = Dictionary(uniqueKeysWithValues: (prior?.tiles ?? []).map { ($0.region, $0) })
            var regions = changes
            if !changes.isEmpty, capture.pinnedResources.indices.contains(index),
               capture.pinnedResources[index].texture === texture {
                regions = try changes.filter { region in
                    if capture.pinnedResources[index].needsReadback(in: region) { return true }
                    tiles[region] = try encoder.clear(region: region,
                        byteCount: region.width * region.height * encoding.bytesPerPixel)
                    return false
                }
            }
            for start in stride(from: 0, to: regions.count, by: 4) {
                try context?.check()
                let batch = regions[start..<min(start + 4, regions.count)]
                let requests = batch.map { LayerTextureRegionSnapshotRequest(texture: texture, originX: $0.originX,
                    originY: $0.originY, width: $0.width, height: $0.height) }
                try autoreleasepool {
                    let start = recording ? DispatchTime.now().uptimeNanoseconds : 0
                    let snapshots = try serializer.enqueueRegionSnapshots(requests).read()
                    if recording { readbackNS += DispatchTime.now().uptimeNanoseconds - start }
                    guard snapshots.count == batch.count else { throw CocoaError(.fileReadCorruptFile) }
                    for (region, snapshot) in zip(batch, snapshots) {
                        bytesRead += snapshot.pixelData.count
                        tiles[region] = try encoder.encode(region: region, pixels: snapshot.pixelData)
                    }
                }
            }
            manifest.resources.append(.init(key: key, cursor: journal.cursor, tiles: try allRegions.map {
                guard let tile = tiles[$0] else { throw PersistenceError.invalidProject("缺少图层分块") }
                return tile
            }, pixelEncoding: encoding))
            let bpp = encoding.bytesPerPixel
            placeholders.append(.init(layerID: key.layerID, resourceKind: key.kind, texture: .init(width: 1,
                height: 1, bytesPerRow: bpp, pixelData: Data(count: bpp), encoding: encoding)))
        }
        // index() below validates the encoded manifest read back from staging before commit.
        let retained = Set(manifest.resources.flatMap { $0.tiles.map(\.sha256) })
        for hash in oldHashes.subtracting(retained) { try database.remove(hash) }
        let metadata = ProjectArchivePayload(package: .fromWorkspace(capture.workspace, layerSnapshots: placeholders),
            referenceImages: capture.referenceImages, savedSnapshots: capture.savedSnapshots, previewPNGData: previewPNG)
        let generation = UUID()
        try writeMetadata(metadata, manifest: manifest, generation: generation, database: database,
                          previousMetadataBytes: previous?.0.metadataBytes ?? 0, limits: limits, context: context)
        try context?.check()
        try database.execute("COMMIT")
        if recording { audit.recordDuration("ProjectSave.tileReadback", ms: Double(readbackNS) / 1_000_000) }
        return .init(baseline: .init(generation: generation, journals: capture.tileJournals),
                     statistics: .init(pixelBytesRead: bytesRead, compressedPixelBytesWritten: encoder.bytesWritten, changedTileCount: count))
    }

    private static func writeMetadata(_ metadata: ProjectArchivePayload, manifest: IncrementalRecoveryManifest,
                                      generation: UUID, database: ProjectTileDatabase, previousMetadataBytes: Int,
                                      limits: ProjectArchiveReadLimits, context: ProjectReadContext?) throws {
        try temporary { directory in
            let package = directory.appendingPathComponent("metadata")
            let flat = directory.appendingPathComponent("metadata.aar")
            try ProjectArchiveV2Writer(limits: limits).writeFlatArchiveStagingPackage(metadata, to: package, context: context)
            try ProjectArchiveFlatContainer().encodePackage(at: package, to: flat, context: context)
            let bytes = try Data(contentsOf: flat, options: .mappedIfSafe)
            for offset in stride(from: 0, to: bytes.count, by: chunkSize) {
                try context?.check()
                try database.put("m/\(offset)", bytes.subdata(in: offset..<min(offset + chunkSize, bytes.count)))
            }
            let chunks = (bytes.count + chunkSize - 1) / chunkSize
            for offset in stride(from: chunks * chunkSize, to: previousMetadataBytes, by: chunkSize) {
                try database.remove("m/\(offset)")
            }
            let manifestBytes = try JSONEncoder().encode(manifest)
            guard manifestBytes.count <= limits.maximumManifestBytes else { throw ProjectArchiveV2Error.manifestTooLarge(manifestBytes.count) }
            let header = Header(generation: generation, metadataBytes: bytes.count, manifestDigest: ProjectReferenceImageHash.sha256Hex(manifestBytes))
            try database.put("manifest", manifestBytes)
            try database.put("header", JSONEncoder().encode(header))
            let verified = try index(database, limits: limits)
            // The encoded archive is still available. Compare every staged chunk
            // to it before unpacking, avoiding a second full temporary copy.
            guard verified.0.generation == generation, verified.0.metadataBytes == bytes.count,
                  verified.0.manifestDigest == header.manifestDigest else { throw CocoaError(.fileReadCorruptFile) }
            for offset in stride(from: 0, to: bytes.count, by: chunkSize) {
                try context?.check()
                let end = min(offset + chunkSize, bytes.count)
                let stored = try database.read("m/\(offset)", maximum: end - offset)
                guard stored == bytes[offset..<end] else { throw CocoaError(.fileReadCorruptFile) }
            }
            try ProjectArchiveFlatContainer().withExtractedPackage(from: flat, limits: limits, context: context) { directory in
                let reader = ProjectArchiveV2Reader(limits: limits, context: context)
                let inspection = try reader.validateArchive(at: directory)
                _ = try IncrementalRecoveryArchive.inspect(metadata: inspection, manifest: verified.1, limits: limits)
            }
        }
    }
}
