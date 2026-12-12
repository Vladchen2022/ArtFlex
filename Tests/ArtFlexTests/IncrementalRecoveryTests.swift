import Foundation
import Testing
@testable import ArtFlex

struct IncrementalRecoveryTests {
    @Test func repeatedTilesDecodeOnceAndRejectInconsistentLengths() throws {
        let size = CanvasSize(width: 1024, height: 512)
        let grid = try #require(TileGrid(canvasSize: size))
        let key = LayerResourceKey(layerID: LayerID(), kind: .content)
        let tiles = grid.intersections(with: grid.canvasBounds).map {
            RecoveryTile(region: $0.canvasRegion, sha256: String(repeating: "a", count: 64),
                storedBytes: 25, byteCount: 512 * 512 * 4)
        }
        var manifest = IncrementalRecoveryManifest(canvasSize: size, documentID: UUID(),
            resources: [.init(key: key, cursor: LayerChangeJournal().cursor, tiles: tiles)])
        try IncrementalRecoveryArchive.validate(manifest, limits: .standard)
        var reads = 0
        let result = try IncrementalRecoveryArchive.assemble(manifest, context: nil, consumeLayer: nil) { tile in
            reads += 1
            return Data(repeating: 198, count: tile.byteCount)
        }
        #expect(reads == 1)
        #expect(result.first?.texture.pixelData == Data(repeating: 198, count: 1024 * 512 * 4))
        manifest.resources[0].tiles[1].storedBytes += 1
        #expect(throws: (any Error).self) { try IncrementalRecoveryArchive.validate(manifest, limits: .standard) }
    }

    @Test @MainActor func legacyRecoveryUpgradesAndFailedStagingKeepsAcceptedGeneration() throws {
        let metal = try #require(MetalDeviceContext())
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ArtFlex-RecoveryUpgrade-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        var workspace = WorkspaceState.stageOneDefault
        workspace.document.canvasSize = .init(width: 32, height: 32)
        let state = WorkspaceStore(state: workspace)
        let surfaces = StageOneLayerSurfaceStore()
        surfaces.prepareTextures(for: workspace.document, metal: metal)
        let controller = PersistenceController(workspaceStore: state, layerSurfaceStore: surfaces,
            serializer: .init(metalContext: metal), recoveryRootURL: root)
        try controller.saveRecoveryProject()
        let old = try controller.openProject(from: controller.recoveryProjectURL)
        let capture = try controller.freezeIncrementalRecovery()
        let stage = try controller.makeRecoveryStagingURL()
        try controller.writeIncrementalRecovery(capture, to: stage)
        try controller.installRecoveryProject(from: stage)
        let current = try controller.openProject(from: controller.recoveryProjectURL)
        #expect(current.layerSnapshots == old.layerSnapshots)
        let backup = try #require(RecoveryCatalog.candidates(in: root).dropFirst().first)
        #expect(try controller.openProject(from: backup).layerSnapshots == old.layerSnapshots)
        let badStage = try controller.makeRecoveryStagingURL()
        try Data([0]).write(to: badStage)
        #expect(throws: (any Error).self) {
            try controller.writeIncrementalRecovery(controller.freezeIncrementalRecovery(), to: badStage)
        }
        controller.discardRecoveryStagingProject(at: badStage)
        #expect(try controller.openProject(from: controller.recoveryProjectURL).layerSnapshots == current.layerSnapshots)
    }

    @Test @MainActor func changedTilesOnlyAreCapturedAndEveryGenerationOpensIndependently() throws {
        let metal = try #require(MetalDeviceContext())
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ArtFlex-Incremental-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        var workspace = WorkspaceState.stageOneDefault
        workspace.document.canvasSize = .init(width: 1200, height: 1000)
        let state = WorkspaceStore(state: workspace)
        let surfaces = StageOneLayerSurfaceStore()
        surfaces.prepareTextures(for: workspace.document, metal: metal)
        let serializer = LayerTextureSerializer(metalContext: metal)
        let controller = PersistenceController(workspaceStore: state, layerSurfaceStore: surfaces,
            serializer: serializer, recoveryRootURL: root)
        let layerID = workspace.document.activeLayerID
        let id = try #require(surfaces.surfaceID(for: layerID))
        let first = try controller.freezeIncrementalRecovery()
        #expect(first.changedTiles.count == 12)
        let firstStage = try controller.makeRecoveryStagingURL()
        try controller.writeIncrementalRecovery(first, to: firstStage)
        try controller.installRecoveryProject(from: firstStage)
        let unchanged = try controller.freezeIncrementalRecovery()
        #expect(unchanged.changedTiles.isEmpty)
        let region = PixelRegion(originX: 100, originY: 50, width: 2, height: 2)
        let texture = try #require(surfaces.writableTexture(for: id, region: region))
        let pixels = Data(repeating: 127, count: 16)
        try serializer.restore(snapshot: .init(width: 2, height: 2, bytesPerRow: 8, pixelData: pixels),
                               into: texture, destinationX: 100, destinationY: 50)
        let second = try controller.freezeIncrementalRecovery()
        #expect(second.changedTiles.count == 1)
        #expect(second.copiedPixelBytes == 512 * 512 * 4)
        // Later edits cannot race the private regional clone.
        let live = try #require(surfaces.writableTexture(for: id, region: region))
        try serializer.restore(snapshot: .init(width: 2, height: 2, bytesPerRow: 8, pixelData: Data(count: 16)),
                               into: live, destinationX: 100, destinationY: 50)
        let secondStage = try controller.makeRecoveryStagingURL()
        try controller.writeIncrementalRecovery(second, to: secondStage)
        try controller.installRecoveryProject(from: secondStage)
        let restored = try controller.openProject(from: controller.recoveryProjectURL)
        let saved = try #require(restored.layerSnapshots.first { $0.layerID == layerID })
        #expect(saved.texture.pixelData[(50 * 1200 + 100) * 4] == 127)
        let backup = try #require(RecoveryCatalog.candidates(in: root).dropFirst().first)
        let older = try controller.openProject(from: backup)
        #expect(older.layerSnapshots.allSatisfy { $0.texture.pixelData.allSatisfy { $0 == 0 } })
        // An in-place overwrite (not atomic replacement) must not damage another generation.
        let oldManifest = try IncrementalRecoveryArchive.manifest(at: backup, limits: .standard)
        let common = try #require(oldManifest.resources.first?.tiles.first)
        let oldURL = backup.appendingPathComponent("tiles").appendingPathComponent(common.filename)
        let writer = try FileHandle(forWritingTo: oldURL)
        try writer.truncate(atOffset: 0)
        try writer.close()
        #expect(throws: (any Error).self) { try controller.openProject(from: backup) }
        #expect(try controller.openProject(from: controller.recoveryProjectURL).layerSnapshots == restored.layerSnapshots)
        try FileManager.default.removeItem(at: backup)
        #expect(try controller.openProject(from: controller.recoveryProjectURL).layerSnapshots == restored.layerSnapshots)
        // Removing one generation does not remove any current-generation data.
        let manifest = try IncrementalRecoveryArchive.manifest(at: controller.recoveryProjectURL, limits: .standard)
        let file = try #require(manifest.resources.first?.tiles.first)
        try Data([255]).write(to: controller.recoveryProjectURL.appendingPathComponent("tiles").appendingPathComponent(file.filename), options: .atomic)
        #expect(throws: (any Error).self) { try controller.openProject(from: controller.recoveryProjectURL) }
    }

    @Test @MainActor func recoverySummarySkipsGenerationWithMissingOrTruncatedTiles() throws {
        let metal = try #require(MetalDeviceContext())
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ArtFlex-RecoverySummary-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        var workspace = WorkspaceState.stageOneDefault
        workspace.document.canvasSize = .init(width: 16, height: 16)
        let state = WorkspaceStore(state: workspace)
        let surfaces = StageOneLayerSurfaceStore()
        surfaces.prepareTextures(for: workspace.document, metal: metal)
        let serializer = LayerTextureSerializer(metalContext: metal)
        let controller = PersistenceController(workspaceStore: state, layerSurfaceStore: surfaces,
            serializer: serializer, recoveryRootURL: root)

        func saveGeneration(named name: String) throws {
            state.updateDocument { $0.metadata.name = name }
            let capture = try controller.freezeIncrementalRecovery()
            let staging = try controller.makeRecoveryStagingURL()
            try controller.writeIncrementalRecovery(capture, to: staging)
            try controller.installRecoveryProject(from: staging)
        }
        try saveGeneration(named: "较早画稿")
        let layerID = workspace.document.activeLayerID
        let surfaceID = try #require(surfaces.surfaceID(for: layerID))
        let pixel = PixelRegion(originX: 0, originY: 0, width: 1, height: 1)
        let texture = try #require(surfaces.writableTexture(for: surfaceID, region: pixel))
        try serializer.restore(snapshot: .init(width: 1, height: 1, bytesPerRow: 4, pixelData: Data([0, 0, 127, 255])),
                               into: texture, destinationX: 0, destinationY: 0)
        try saveGeneration(named: "较新画稿")
        #expect(try controller.recoverySummary().name == "较新画稿")
        #expect(try !controller.recoverySummary().isOlderGeneration)

        let newest = controller.recoveryProjectURL
        let manifest = try IncrementalRecoveryArchive.manifest(at: newest, limits: .standard)
        let tile = try #require(manifest.resources.first { $0.key.layerID == layerID }?.tiles.first)
        let tileURL = newest.appendingPathComponent("tiles").appendingPathComponent(tile.filename)
        let original = try Data(contentsOf: tileURL)
        try FileManager.default.removeItem(at: tileURL)
        #expect(try controller.recoverySummary().name == "较早画稿")
        #expect(try controller.recoverySummary().isOlderGeneration)
        let restored = try controller.openBestAvailableRecoveryProject().result
        #expect(restored.workspace.document.metadata.name == "较早画稿")
        #expect(restored.restoredOlderRecovery)

        try Data(original.dropLast()).write(to: tileURL, options: .atomic)
        #expect(try controller.recoverySummary().name == "较早画稿")
        var corrupted = original
        corrupted[0] ^= 0xff
        try corrupted.write(to: tileURL, options: .atomic)
        #expect(try controller.recoverySummary().name == "较新画稿")
        #expect(try controller.openBestAvailableRecoveryProject().result.restoredOlderRecovery)
        try original.write(to: tileURL, options: .atomic)
        #expect(try controller.recoverySummary().name == "较新画稿")
        #expect(try !controller.openBestAvailableRecoveryProject().result.restoredOlderRecovery)
    }
}
