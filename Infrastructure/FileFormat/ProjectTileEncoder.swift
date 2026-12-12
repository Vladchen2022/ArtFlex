import Foundation

/// One save owns one table. Repeated pixels share a blob, never an edit identity.
/// Unmapped sparse tiles also share the cost of hashing the zero buffer.
struct ProjectTileEncoder {
    private var storedSizes: [String: Int] = [:]
    private var zeroHashes: [Int: String] = [:]
    private(set) var bytesWritten = 0
    private let existing: (String) throws -> Data?
    private let store: (RecoveryTile, Data) throws -> Void

    init(existing: @escaping (String) throws -> Data? = { _ in nil },
         store: @escaping (RecoveryTile, Data) throws -> Void) {
        self.existing = existing
        self.store = store
    }

    mutating func encode(region: PixelRegion, pixels: Data) throws -> RecoveryTile {
        let digest = ProjectReferenceImageHash.sha256Hex(pixels)
        var tile = RecoveryTile(region: region, sha256: digest, storedBytes: 0, byteCount: pixels.count)
        if let size = storedSizes[digest] {
            tile.storedBytes = size
        } else {
            if let stored = try existing(digest) {
                tile.storedBytes = stored.count
                _ = try IncrementalRecoveryArchive.decode(tile, stored: stored)
            } else {
                let compressed = try ZlibCodec.compress(pixels)
                tile.storedBytes = compressed.count
                try store(tile, compressed)
                bytesWritten += tile.storedBytes
            }
            storedSizes[digest] = tile.storedBytes
        }
        return tile
    }

    mutating func clear(region: PixelRegion, byteCount: Int) throws -> RecoveryTile {
        if let hash = zeroHashes[byteCount], let size = storedSizes[hash] {
            return RecoveryTile(region: region, sha256: hash, storedBytes: size, byteCount: byteCount)
        }
        let tile = try encode(region: region, pixels: Data(count: byteCount))
        zeroHashes[byteCount] = tile.sha256
        return tile
    }
}
