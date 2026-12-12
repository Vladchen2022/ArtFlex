import Foundation

struct LayerResourceKey: Codable, Hashable, Sendable {
    var layerID: LayerID
    var kind: LayerHistoryResourceKind
}

/// A consumer keeps its own cursor. Capturing recovery cannot consume another consumer's changes.
struct LayerChangeCursor: Codable, Sendable, Equatable {
    var epoch: UUID
    var revision: UInt64
}

struct LayerChangeJournal: Sendable {
    private(set) var epoch = UUID()
    private(set) var revision: UInt64 = 1
    private var fullRevision: UInt64 = 1
    private struct TileEdit: Sendable {
        let revision: UInt64
        let identity: UUID
    }
    private var fullIdentity = UUID()
    private var tileRevisions: [TileCoordinate: TileEdit] = [:]

    func identity(of tile: TileCoordinate) -> UUID {
        tileRevisions[tile]?.identity ?? fullIdentity
    }

    var cursor: LayerChangeCursor { .init(epoch: epoch, revision: revision) }

    mutating func markAll() {
        advance()
        fullRevision = revision
        fullIdentity = UUID()
        tileRevisions.removeAll(keepingCapacity: true)
    }

    mutating func mark(_ region: PixelRegion, canvasSize: CanvasSize) {
        guard let grid = TileGrid(canvasSize: canvasSize) else { return }
        let tiles = grid.coordinates(intersecting: region)
        guard !tiles.isEmpty else { return }
        advance()
        let edit = TileEdit(revision: revision, identity: UUID())
        for tile in tiles { tileRevisions[tile] = edit }
    }

    func changedRegions(since cursor: LayerChangeCursor?, canvasSize: CanvasSize) -> [PixelRegion] {
        guard let grid = TileGrid(canvasSize: canvasSize) else { return [] }
        guard let cursor, cursor.epoch == epoch, cursor.revision >= fullRevision,
              cursor.revision <= revision else {
            return grid.intersections(with: grid.canvasBounds).map(\.canvasRegion)
        }
        return tileRevisions.filter { $0.value.revision > cursor.revision }
            .keys.sorted { ($0.y, $0.x) < ($1.y, $1.x) }.compactMap(grid.bounds(for:))
    }

    /// Saved journals retain the identity of each tile, including changes made on independent editing branches.
    func changedRegions(comparedTo saved: Self?, canvasSize: CanvasSize) -> [PixelRegion] {
        guard let grid = TileGrid(canvasSize: canvasSize) else { return [] }
        guard let saved, saved.epoch == epoch, saved.fullIdentity == fullIdentity else {
            return grid.intersections(with: grid.canvasBounds).map(\.canvasRegion)
        }
        let candidates = Set(tileRevisions.keys).union(saved.tileRevisions.keys)
        return candidates.filter { tileRevisions[$0]?.identity != saved.tileRevisions[$0]?.identity }
            .sorted { ($0.y, $0.x) < ($1.y, $1.x) }.compactMap(grid.bounds(for:))
    }

    private mutating func advance() {
        if revision == .max {
            epoch = UUID()
            fullIdentity = UUID()
            revision = 1
            fullRevision = 1
            tileRevisions.removeAll()
        } else {
            revision += 1
        }
    }
}
