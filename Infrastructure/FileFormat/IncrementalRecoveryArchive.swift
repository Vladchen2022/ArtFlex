import Foundation
import Metal

struct RecoveryTile: Codable, Sendable, Equatable {
    var region: PixelRegion
    var sha256: String
    var storedBytes: Int
    var byteCount: Int
    var filename: String { sha256 + ".zlib" }
}

struct RecoveryResource: Codable, Sendable {
    var key: LayerResourceKey
    var cursor: LayerChangeCursor
    var tiles: [RecoveryTile]
    var pixelEncoding: CanvasPixelEncoding? = nil
    var encoding: CanvasPixelEncoding { pixelEncoding ?? (key.kind == .mask ? .grayscale8 : .premultipliedBGRA8SRGB) }
}

struct IncrementalRecoveryManifest: Codable, Sendable {
    static let filename = "incremental.json"
    var version = 1
    var canvasSize: CanvasSize
    var documentID: UUID
    var resources: [RecoveryResource]
}

struct FrozenRecoveryTile: @unchecked Sendable {
    var key: LayerResourceKey
    var region: PixelRegion
    var texture: MTLTexture
}

/// An independently owned composite; callers never mutate it after capture.
struct RecoveryPreviewTexture: @unchecked Sendable {
    let texture: MTLTexture
    init(_ texture: MTLTexture) { self.texture = texture }
}

struct FrozenRecoveryCapture: @unchecked Sendable {
    var metadata: ProjectArchivePayload
    var manifest: IncrementalRecoveryManifest
    var changedTiles: [FrozenRecoveryTile]
    var previousURL: URL?
    var copiedPixelBytes: Int
    var preview: RecoveryPreviewTexture? = nil
}

/// Regional copies are submitted at the editing boundary; only the recovery worker waits.
struct QueuedRecoveryCapture: Sendable {
    var metadata: ProjectArchivePayload
    var manifest: IncrementalRecoveryManifest
    var tileDescriptors: [(key: LayerResourceKey, region: PixelRegion)]
    var textureBatch: DeferredTextureCloneBatch
    var previousURL: URL?
    var copiedPixelBytes: Int
    var preview: RecoveryPreviewTexture? = nil

    func waitUntilReady() throws -> FrozenRecoveryCapture {
        let textures = try textureBatch.waitUntilReady()
        guard textures.count == tileDescriptors.count else {
            throw PersistenceError.invalidProject("自动恢复冻结区域数量不一致")
        }
        return .init(metadata: metadata, manifest: manifest,
            changedTiles: zip(tileDescriptors, textures).map { descriptor, texture in
                .init(key: descriptor.key, region: descriptor.region, texture: texture)
            }, previousURL: previousURL, copiedPixelBytes: copiedPixelBytes, preview: preview)
    }
}

/// Recovery generations are self-contained. Immutable compressed tiles are hard-linked between
/// generations, never referenced by a mutable chain; deleting an older generation is safe.
enum IncrementalRecoveryArchive {
    static func exists(at url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.appendingPathComponent(IncrementalRecoveryManifest.filename).path)
    }

    static func manifest(at url: URL, limits: ProjectArchiveReadLimits) throws -> IncrementalRecoveryManifest {
        let manifestURL = url.appendingPathComponent(IncrementalRecoveryManifest.filename)
        let data = try readRegularFile(manifestURL, maximumBytes: limits.maximumManifestBytes)
        let result = try JSONDecoder().decode(IncrementalRecoveryManifest.self, from: data)
        try validate(result, limits: limits)
        return result
    }

    static func validate(_ result: IncrementalRecoveryManifest, limits: ProjectArchiveReadLimits) throws {
        guard result.version == 1, result.canvasSize.width > 0, result.canvasSize.height > 0,
              result.canvasSize.width <= limits.maximumCanvasEdge, result.canvasSize.height <= limits.maximumCanvasEdge,
              result.canvasSize.width * result.canvasSize.height <= limits.maximumCanvasPixelCount,
              result.resources.count <= limits.maximumLayerCount,
              Set(result.resources.map(\.key)).count == result.resources.count,
              let grid = TileGrid(canvasSize: result.canvasSize) else {
            throw PersistenceError.invalidProject("增量恢复清单无效")
        }
        let expected = Set(grid.intersections(with: grid.canvasBounds).map(\.canvasRegion))
        var total = 0
        for resource in result.resources {
            guard resource.tiles.count == expected.count,
                  Set(resource.tiles.map(\.region)) == expected else {
                throw PersistenceError.invalidProject("增量恢复分块不完整或重叠")
            }
            let bpp = resource.encoding.bytesPerPixel
            for tile in resource.tiles {
                guard tile.sha256.count == 64, tile.sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                      tile.storedBytes > 0, tile.storedBytes <= limits.maximumStoredAssetBytes,
                      tile.byteCount == tile.region.width * tile.region.height * bpp else {
                    throw PersistenceError.invalidProject("增量恢复分块描述无效")
                }
                let (sum, overflow) = total.addingReportingOverflow(tile.byteCount)
                guard !overflow, sum <= limits.maximumTotalUncompressedBytes else { throw ProjectArchiveV2Error.totalAssetSizeTooLarge }
                total = sum
            }
        }
    }

    static func write(_ capture: FrozenRecoveryCapture, serializer: LayerTextureSerializer,
                      to url: URL, limits: ProjectArchiveReadLimits) throws {
        let manager = FileManager.default
        guard !manager.fileExists(atPath: url.path) else { throw CocoaError(.fileWriteFileExists) }
        try manager.createDirectory(at: url.appendingPathComponent("tiles"), withIntermediateDirectories: true)
        var manifest = capture.manifest
        var changed: [LayerResourceKey: [PixelRegion: RecoveryTile]] = [:]
        for item in capture.changedTiles {
            try Task.checkCancellation()
            let pixels = try serializer.snapshot(texture: item.texture).pixelData
            let compressed = try ZlibCodec.compress(pixels)
            let tile = RecoveryTile(region: item.region, sha256: ProjectReferenceImageHash.sha256Hex(pixels),
                                    storedBytes: compressed.count, byteCount: pixels.count)
            let target = url.appendingPathComponent("tiles").appendingPathComponent(tile.filename)
            if !manager.fileExists(atPath: target.path) { try compressed.write(to: target, options: .atomic) }
            changed[item.key, default: [:]][item.region] = tile
        }
        for index in manifest.resources.indices {
            let key = manifest.resources[index].key
            let old = Dictionary(uniqueKeysWithValues: manifest.resources[index].tiles.map { ($0.region, $0) })
            guard let grid = TileGrid(canvasSize: manifest.canvasSize) else { throw CocoaError(.fileWriteUnknown) }
            manifest.resources[index].tiles = try grid.intersections(with: grid.canvasBounds).map { entry in
                let region = entry.canvasRegion
                if let tile = changed[key]?[region] { return tile }
                guard let tile = old[region], let previous = capture.previousURL else {
                    throw PersistenceError.invalidProject("缺少增量恢复底稿分块")
                }
                let target = url.appendingPathComponent("tiles").appendingPathComponent(tile.filename)
                if !manager.fileExists(atPath: target.path) {
                    let source = previous.appendingPathComponent("tiles").appendingPathComponent(tile.filename)
                    // Verify before inheriting; a corrupt old tile must not silently poison all generations.
                    _ = try readTile(tile, at: previous, limits: limits)
                    do { try manager.linkItem(at: source, to: target) }
                    catch { try manager.copyItem(at: source, to: target) }
                }
                return tile
            }
        }
        try ProjectArchiveV2Writer(limits: limits).write(capture.metadata, to: url.appendingPathComponent("metadata"))
        let data = try JSONEncoder().encode(manifest)
        guard data.count <= limits.maximumManifestBytes else { throw ProjectArchiveV2Error.manifestTooLarge(data.count) }
        try data.write(to: url.appendingPathComponent(IncrementalRecoveryManifest.filename), options: .atomic)
        _ = try inspect(at: url, limits: limits)
    }

    static func inspect(at url: URL, limits: ProjectArchiveReadLimits,
                        verifyTileFiles: Bool = false,
                        context: ProjectReadContext? = nil) throws -> ProjectOpenInspection {
        try context?.check()
        let manifest = try manifest(at: url, limits: limits)
        let inspection = try inspect(at: url, manifest: manifest, limits: limits, context: context)
        guard verifyTileFiles else { return inspection }
        let directory = url.appendingPathComponent("tiles")
        let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else { throw CocoaError(.fileReadCorruptFile) }

        // Inspection checks each distinct file's metadata. Pixel reads still verify its checksum.
        var storedSizes: [String: Int] = [:]
        for resource in manifest.resources {
            try context?.check()
            for tile in resource.tiles {
                let filename = tile.filename
                let size = try storedSizes[filename] ?? regularFileSize(
                    directory.appendingPathComponent(filename), maximumBytes: limits.maximumStoredAssetBytes)
                guard size == tile.storedBytes else { throw CocoaError(.fileReadCorruptFile) }
                storedSizes[filename] = size
            }
        }
        return inspection
    }

    private static func inspect(at url: URL, manifest: IncrementalRecoveryManifest,
                                limits: ProjectArchiveReadLimits,
                                context: ProjectReadContext? = nil) throws -> ProjectOpenInspection {
        let metadata = try ProjectArchiveV2Reader(limits: limits, context: context)
            .inspect(from: url.appendingPathComponent("metadata"))
        return try inspect(metadata: metadata, manifest: manifest, limits: limits)
    }

    static func inspect(metadata: ProjectArchiveInspection, manifest: IncrementalRecoveryManifest,
                        limits: ProjectArchiveReadLimits) throws -> ProjectOpenInspection {
        let doc = metadata.workspace.document
        var expected = Set(doc.paintLayers.map { LayerResourceKey(layerID: $0.id, kind: .content) })
        for layer in doc.paintLayers where layer.mask != nil { expected.insert(.init(layerID: layer.id, kind: .mask)) }
        guard manifest.canvasSize == doc.canvasSize, manifest.documentID == doc.metadata.drawingStatsID,
              manifest.resources.allSatisfy({ $0.encoding == ($0.key.kind == .mask ? .grayscale8 : doc.colorStandard.pixelFormat.encoding) }),
              Set(manifest.resources.map(\.key)) == expected else { throw PersistenceError.invalidProject("增量恢复文档与像素不一致") }
        let bytes = manifest.resources.reduce(0) { $0 + $1.tiles.reduce(0) { $0 + $1.byteCount } }
        let (total, overflow) = bytes.addingReportingOverflow(metadata.totalUncompressedAssetBytes)
        guard !overflow, total <= limits.maximumTotalUncompressedBytes else { throw ProjectArchiveV2Error.totalAssetSizeTooLarge }
        return .init(workspace: metadata.workspace, savedSnapshotByteCounts: metadata.savedSnapshotByteCounts,
                     referenceArchiveBytes: metadata.referenceArchiveBytes,
                     estimatedReferenceResidentBytes: metadata.estimatedReferenceResidentBytes,
                     totalUncompressedAssetBytes: total, storageFormat: .archiveV2)
    }

    static func read(at url: URL, limits: ProjectArchiveReadLimits, context: ProjectReadContext? = nil,
                     consumeLayer: ((LayerHistorySnapshot, CanvasSize) throws -> Void)? = nil) throws -> ProjectArchivePayload {
        try context?.check()
        let manifest = try manifest(at: url, limits: limits)
        _ = try inspect(at: url, manifest: manifest, limits: limits)
        var payload = try ProjectArchiveV2Reader(limits: limits, context: context).read(from: url.appendingPathComponent("metadata"))
        payload.package.layerSnapshots = try assemble(manifest, context: context, consumeLayer: consumeLayer) {
            try readTile($0, at: url, limits: limits)
        }
        return payload
    }

    static func assemble(_ manifest: IncrementalRecoveryManifest, context: ProjectReadContext?,
                         consumeLayer: ((LayerHistorySnapshot, CanvasSize) throws -> Void)?,
                         pixelsForTile: (RecoveryTile) throws -> Data) throws -> [LayerHistorySnapshot] {
        try manifest.resources.enumerated().map { index, resource in
            try context?.check()
            context?.report(.layers, completed: index, total: manifest.resources.count)
            let bpp = resource.encoding.bytesPerPixel
            let rowBytes = manifest.canvasSize.width * bpp
            var pixels = Data(count: rowBytes * manifest.canvasSize.height)
            for tile in resource.tiles {
                try context?.check()
                let bytes = try pixelsForTile(tile)
                pixels.withUnsafeMutableBytes { target in
                    bytes.withUnsafeBytes { source in
                        for row in 0..<tile.region.height {
                            memcpy(target.baseAddress!.advanced(by: (tile.region.originY + row) * rowBytes + tile.region.originX * bpp),
                                   source.baseAddress!.advanced(by: row * tile.region.width * bpp), tile.region.width * bpp)
                        }
                    }
                }
            }
            var snapshot = LayerHistorySnapshot(layerID: resource.key.layerID, resourceKind: resource.key.kind,
                texture: .init(width: manifest.canvasSize.width, height: manifest.canvasSize.height,
                               bytesPerRow: rowBytes, pixelData: pixels, encoding: resource.encoding))
            if let consumeLayer { try consumeLayer(snapshot, manifest.canvasSize); snapshot.texture.pixelData = Data() }
            return snapshot
        }
    }

    private static func readTile(_ tile: RecoveryTile, at url: URL, limits: ProjectArchiveReadLimits) throws -> Data {
        let directory = url.appendingPathComponent("tiles")
        guard try directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { throw CocoaError(.fileReadCorruptFile) }
        let stored = try readRegularFile(directory.appendingPathComponent(tile.filename), maximumBytes: limits.maximumStoredAssetBytes)
        return try decode(tile, stored: stored)
    }

    static func decode(_ tile: RecoveryTile, stored: Data) throws -> Data {
        guard stored.count == tile.storedBytes else { throw CocoaError(.fileReadCorruptFile) }
        let bytes = try ZlibCodec.decompress(stored, expectedSize: tile.byteCount)
        guard ProjectReferenceImageHash.sha256Hex(bytes) == tile.sha256 else { throw ProjectArchiveV2Error.checksumMismatch(tile.filename) }
        return bytes
    }

    private static func readRegularFile(_ url: URL, maximumBytes: Int) throws -> Data {
        _ = try regularFileSize(url, maximumBytes: maximumBytes)
        return try Data(contentsOf: url, options: [.mappedIfSafe])
    }

    private static func regularFileSize(_ url: URL, maximumBytes: Int) throws -> Int {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let count = values.fileSize, count >= 0, count <= maximumBytes else { throw CocoaError(.fileReadCorruptFile) }
        return count
    }
}
