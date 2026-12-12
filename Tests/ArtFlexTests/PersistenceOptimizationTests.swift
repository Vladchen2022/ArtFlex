import Foundation
import Metal
import Testing
@testable import ArtFlex

@MainActor
struct PersistenceOptimizationTests {
    private struct Fixture {
        let metal: MetalDeviceContext
        let workspace: WorkspaceStore
        let surfaces: StageOneLayerSurfaceStore
        let serializer: LayerTextureSerializer
        let controller: PersistenceController
        let root: URL
    }

    private func fixture(format: ArtPixelFormat = .rgba8, cacheBytes: Int = 64 * 1024 * 1024,
                         size: CanvasSize = .init(width: 64, height: 48), sparse: Bool = false) throws -> Fixture {
        let metal = try #require(MetalDeviceContext())
        var state = WorkspaceState.stageOneDefault
        state.document.canvasSize = size
        state.document.colorStandard = format == .rgba16Float ? .highPrecision : .stageOneDefault
        state.document.layers[0].mask = LayerMaskDescriptor()
        let workspace = WorkspaceStore(state: state)
        let surfaces = StageOneLayerSurfaceStore(usesSparseStorage: sparse)
        surfaces.prepareTextures(for: state.document, metal: metal)
        let serializer = LayerTextureSerializer(metalContext: metal)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ArtFlex-SaveReuse-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let controller = PersistenceController(workspaceStore: workspace, layerSurfaceStore: surfaces,
            serializer: serializer, recoveryRootURL: root.appendingPathComponent("recovery"),
            versionBackupRootURL: root.appendingPathComponent("versions"), saveResourceCacheMaximumBytes: cacheBytes)
        return .init(metal: metal, workspace: workspace, surfaces: surfaces, serializer: serializer,
                     controller: controller, root: root)
    }

    @Test func recreatedMaskCannotReuseTheDeletedMaskPixels() throws {
        let f = try fixture(size: .init(width: 2048, height: 2048))
        defer { try? FileManager.default.removeItem(at: f.root) }
        let url = f.root.appendingPathComponent("mask.artflex")
        let doc = f.workspace.state.document
        let id = doc.layers[0].id
        let filled = f.surfaces.fillMaskTexture(for: id, value: 0, metal: f.metal)
        try #require(filled)
        func save() throws {
            let capture = try f.controller.enqueueProjectCapture(formalDestination: url).waitUntilReady()
            _ = try f.controller.writeTiledCapture(capture, to: url, recordsVersionBackup: false)
        }
        try save()
        let before = try f.controller.openProject(from: url).layerSnapshots
        f.surfaces.removeMaskTexture(for: id)
        try f.surfaces.requireTextures(for: doc, metal: f.metal)
        try save()
        let after = try f.controller.openProject(from: url).layerSnapshots
        #expect(before != after)
        #expect(after == (try f.controller.captureProjectPayload()).package.layerSnapshots)
    }

    @Test func recoveryDistinguishesIndependentBranchesAtEqualRevision() throws {
        let f = try fixture(size: .init(width: 1025, height: 16))
        defer { try? FileManager.default.removeItem(at: f.root) }
        let id = f.workspace.state.document.activeLayerID
        let surface = try #require(f.surfaces.surfaceID(for: id))
        let key = LayerResourceKey(layerID: id, kind: .content)
        _ = f.surfaces.changeJournal(for: key)
        let origin = f.surfaces.sharedCopy()
        func draw(_ x: Int, _ value: UInt8) throws {
            let region = PixelRegion(originX: x, originY: 0, width: 1, height: 1)
            let texture = try #require(f.surfaces.writableTexture(for: surface, region: region))
            try f.serializer.restore(snapshot: .init(width: 1, height: 1, bytesPerRow: 4,
                pixelData: Data(repeating: value, count: 4)), into: texture, destinationX: x, destinationY: 0)
        }
        func install(_ capture: FrozenRecoveryCapture) throws {
            let stage = try f.controller.makeRecoveryStagingURL()
            try f.controller.writeIncrementalRecovery(capture, to: stage)
            try f.controller.installRecoveryProject(from: stage)
        }
        try draw(2, 42)
        let cursor = f.surfaces.changeJournal(for: key).cursor
        try install(f.controller.freezeIncrementalRecovery())
        f.surfaces.adoptContents(of: origin)
        try draw(1024, 73)
        #expect(cursor == f.surfaces.changeJournal(for: key).cursor)
        let changed = try f.controller.freezeIncrementalRecovery()
        #expect(changed.changedTiles.filter { $0.descriptor.key == key }.count == 2)
        try install(changed)
        let url = f.controller.recoveryProjectURL
        let restored = try f.controller.openProject(from: url)
        #expect(restored.layerSnapshots == (try f.controller.captureProjectPayload()).package.layerSnapshots)
        #expect(try f.controller.freezeIncrementalRecovery().changedTiles.isEmpty)

        var legacy = try IncrementalRecoveryArchive.manifest(at: url, limits: .standard)
        for index in legacy.resources.indices {
            for tile in legacy.resources[index].tiles.indices { legacy.resources[index].tiles[tile].editID = nil }
        }
        try JSONEncoder().encode(legacy).write(to: url.appendingPathComponent(IncrementalRecoveryManifest.filename))
        #expect(try f.controller.openProject(from: url).layerSnapshots == restored.layerSnapshots)
        #expect(try f.controller.freezeIncrementalRecovery().changedTiles.count == legacy.resources.count * 3)
    }

    @Test func sparseSaveAndRecoveryRetainPartialTilesMasksAndClearedPixels() throws {
        for format in [ArtPixelFormat.rgba8, .rgba16Float] {
            let f = try fixture(format: format, size: .init(width: 2051, height: 2048), sparse: true)
            defer { try? FileManager.default.removeItem(at: f.root) }
            let url = f.root.appendingPathComponent("sparse.artflex")
            let id = f.workspace.state.document.activeLayerID
            let surface = try #require(f.surfaces.surfaceID(for: id))
            let sparse = try f.surfaces.freezeRead(for: .init(layerID: id, kind: .content)).mappedRegions != nil
            let empty = f.surfaces.sharedCopy()
            let region = PixelRegion(originX: 2047, originY: 511, width: 4, height: 2)
            let bpp = format.encoding.bytesPerPixel
            let texture = try #require(f.surfaces.writableTexture(for: surface, region: region))
            try f.serializer.restore(snapshot: .init(width: 4, height: 2, bytesPerRow: 4 * bpp,
                pixelData: Data(repeating: 44, count: 8 * bpp), encoding: format.encoding),
                into: texture, destinationX: 2047, destinationY: 511)
            for clear in [false, true] {
                if clear { f.surfaces.adoptContents(of: empty) }
                let expected = try f.controller.captureProjectPayload().package.layerSnapshots
                let capture = try f.controller.enqueueProjectCapture(formalDestination: url).waitUntilReady()
                let result = try f.controller.writeTiledCapture(capture, to: url, recordsVersionBackup: false)
                let work = try #require(result.tileWork)
                let recovery = try f.controller.freezeIncrementalRecovery()
                if sparse {
                    let budget = clear ? 0 : 2051 * 2048 + 4 * 512 * 512 * bpp
                    #expect(work.pixelBytesRead <= budget)
                    #expect(recovery.copiedPixelBytes <= budget)
                }
                let stage = try f.controller.makeRecoveryStagingURL()
                try f.controller.writeIncrementalRecovery(recovery, to: stage)
                try f.controller.installRecoveryProject(from: stage)
                #expect(try f.controller.openProject(from: url).layerSnapshots == expected)
                #expect(try f.controller.openProject(from: f.controller.recoveryProjectURL).layerSnapshots == expected)
            }
        }
    }

    @Test func unchangedSaveReusesContentAndMaskButChangedRegionInvalidatesOnlyItsResource() throws {
        for format in [ArtPixelFormat.rgba8, .rgba16Float] {
            let f = try fixture(format: format)
            defer { try? FileManager.default.removeItem(at: f.root) }
            let expected = try f.controller.captureProjectPayload()
            let first = try f.controller.enqueueProjectCapture().waitUntilReady()
            #expect(first.reusedLayerResources.isEmpty)
            let payload = try f.controller.materializeProjectPayload(from: first, reuseEncodedLayers: true)
            let destination = f.root.appendingPathComponent("test.artflex")
            try f.controller.writeCapturedProject(payload, to: destination, recordsVersionBackup: false)
            #expect(try f.controller.openProject(from: destination).layerSnapshots == expected.package.layerSnapshots)
            f.workspace.updateDocument { $0.metadata.name = "renamed" }
            let unchanged = try f.controller.enqueueProjectCapture().waitUntilReady()
            #expect(unchanged.layerResources.isEmpty)
            #expect(unchanged.reusedLayerResources.count == expected.package.layerSnapshots.count)
            let renamed = try f.controller.materializeProjectPayload(from: unchanged, reuseEncodedLayers: true)
            try f.controller.writeCapturedProject(renamed, to: destination, recordsVersionBackup: false)
            let reopened = try f.controller.openProject(from: destination)
            #expect(reopened.workspace.document.metadata.name == "renamed")
            #expect(reopened.layerSnapshots == expected.package.layerSnapshots)
            let layerID = f.workspace.state.document.activeLayerID
            let surfaceID = try #require(f.surfaces.surfaceID(for: layerID))
            let region = PixelRegion(originX: 3, originY: 5, width: 2, height: 2)
            let live = try #require(f.surfaces.writableTexture(for: surfaceID, region: region))
            let bpp = format.encoding.bytesPerPixel
            var bytes = Data(count: 4 * bpp)
            bytes.withUnsafeMutableBytes { output in
                for offset in stride(from: 0, to: output.count, by: bpp) {
                    CanvasPixelCodec.write(.init(red: 0.25, green: 0.5, blue: 0.75, alpha: 1),
                        into: output, offset: offset, encoding: format.encoding)
                }
            }
            let patch = LayerTextureSnapshot(width: 2, height: 2, bytesPerRow: 2 * bpp,
                pixelData: bytes, encoding: format.encoding)
            try f.serializer.restore(snapshot: patch, into: live, destinationX: 3, destinationY: 5)
            let changed = try f.controller.enqueueProjectCapture().waitUntilReady()
            #expect(changed.layerResources.count == 1)
            #expect(changed.layerResources.first?.layer.id == layerID)
            #expect(changed.reusedLayerResources.count == expected.package.layerSnapshots.count - 1)
            let changedPayload = try f.controller.materializeProjectPayload(from: changed, reuseEncodedLayers: true)
            try f.controller.writeCapturedProject(changedPayload, to: destination, recordsVersionBackup: false)
            #expect(try f.controller.openProject(from: destination).layerSnapshots == f.controller.captureProjectPayload().package.layerSnapshots)
            f.controller.purgeSaveResourceCache()
            #expect(try f.controller.enqueueProjectCapture().waitUntilReady().reusedLayerResources.isEmpty)
        }
    }

    @Test func streamedProjectAndRecoveryKeepSparseEdgesDenseBatchesAndBlackMasks() throws {
        for format in [ArtPixelFormat.rgba8, .rgba16Float] {
            let size = CanvasSize(width: 2051, height: 2049)
            let f = try fixture(format: format, size: size)
            defer { try? FileManager.default.removeItem(at: f.root) }
            let doc = f.workspace.state.document
            let dense = doc.layers[0].id
            let sparse = doc.layers[1].id
            let bpp = format.encoding.bytesPerPixel
            let denseID = try #require(f.surfaces.surfaceID(for: dense))
            let sparseID = try #require(f.surfaces.surfaceID(for: sparse))
            let layer = try #require(f.surfaces.texture(for: denseID))
            let mask = try #require(f.surfaces.maskTexture(for: dense))
            let full = LayerTextureSnapshot(width: size.width, height: size.height, bytesPerRow: size.width * bpp,
                pixelData: Data(repeating: 0x33, count: size.width * size.height * bpp), encoding: format.encoding)
            try f.serializer.restore(snapshot: full, into: layer)
            let black = LayerTextureSnapshot(width: 512, height: 512, bytesPerRow: 512,
                pixelData: Data(count: 512 * 512), encoding: .grayscale8)
            try f.serializer.restore(snapshot: black, into: mask, destinationX: 512, destinationY: 512)
            let corner = try #require(f.surfaces.texture(for: sparseID))
            let dot = LayerTextureSnapshot(width: 1, height: 1, bytesPerRow: bpp,
                pixelData: Data(repeating: 0x31, count: bpp), encoding: format.encoding)
            try f.serializer.restore(snapshot: dot, into: corner, destinationX: size.width - 1, destinationY: size.height - 1)

            let url = f.root.appendingPathComponent("tiles.artflex")
            let capture = try f.controller.enqueueProjectCapture(formalDestination: url).waitUntilReady()
            _ = try f.controller.writeTiledCapture(capture, to: url, recordsVersionBackup: false)
            let staging = try f.controller.makeRecoveryStagingURL()
            try f.controller.writeIncrementalRecovery(f.controller.freezeIncrementalRecovery(), to: staging)
            try f.controller.installRecoveryProject(from: staging)
            let expected = try f.controller.captureProjectPayload().package.layerSnapshots
            for file in [url, f.controller.recoveryProjectURL] {
                let opened = try f.controller.openProject(from: file,
                    stager: .init(metal: f.metal, serializer: f.serializer))
                let prepared = try #require(opened.preparedTextures)
                #expect(opened.layerSnapshots.allSatisfy { $0.texture.pixelData.isEmpty })
                let installed = try prepared.makeStore(for: doc, metal: f.metal, sparse: true)
                for source in expected {
                    let key = LayerResourceKey(layerID: source.layerID, kind: source.resourceKind)
                    let read = try installed.freezeRead(for: key)
                    let bytesMatch = try f.serializer.snapshot(texture: read.texture) == source.texture
                    #expect(bytesMatch)
                    if key.layerID == sparse && SparseLayerTexture.isSupported(by: f.metal.device) {
                        #expect(read.mappedRegions != nil)
                        #expect(read.allocatedBytes < source.texture.pixelData.count / 4)
                    }
                }
                let incomplete = PreparedProjectTextures(textures: Array(prepared.textures.dropLast()))
                #expect(throws: (any Error).self) { try incomplete.makeStore(for: doc, metal: f.metal, sparse: true) }
            }
        }
    }

    @Test func scatteredHalfFloatDotsKeepSparseResidencyAcrossUploadBatches() throws {
        let size = CanvasSize(width: 3072, height: 2048)
        let f = try fixture(format: .rgba16Float, size: size)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let doc = f.workspace.state.document
        let id = doc.activeLayerID
        let surface = try #require(f.surfaces.surfaceID(for: id))
        let texture = try #require(f.surfaces.texture(for: surface))
        let dot = LayerTextureSnapshot(width: 1, height: 1, bytesPerRow: 8,
            pixelData: Data([1, 0, 0, 0, 0, 0, 0, 60]), encoding: .premultipliedRGBA16FloatLinear)
        for i in 0..<6 {
            try f.serializer.restore(snapshot: dot, into: texture, destinationX: i * 512 + 447, destinationY: 2047)
        }
        let url = f.root.appendingPathComponent("dots.artflex")
        do {
            let capture = try f.controller.enqueueProjectCapture(formalDestination: url).waitUntilReady()
            _ = try f.controller.writeTiledCapture(capture, to: url, recordsVersionBackup: false)
        }
        let opened = try f.controller.openProject(from: url, stager: .init(metal: f.metal, serializer: f.serializer))
        let prepared = try #require(opened.preparedTextures)
        let layer = try #require(prepared.textures.first { $0.key == .init(layerID: id, kind: .content) })
        let denseBytes = size.width * size.height * 8
        #expect(f.metal.workingResourceBudget.reservedBytes < denseBytes)
        if SparseLayerTexture.isSupported(by: f.metal.device) {
            #expect(layer.pixels.allocatedBytes < denseBytes / 4)
        }
        let match = try f.serializer.snapshot(texture: layer.texture) == f.serializer.snapshot(texture: texture)
        #expect(match)
    }

    @Test func streamedReadRejectsCancellationAndBadDataBeforeAdoption() throws {
        let f = try fixture(size: .init(width: 2048, height: 2048))
        defer { try? FileManager.default.removeItem(at: f.root) }
        let url = f.root.appendingPathComponent("bad.artflex")
        do {
            let capture = try f.controller.enqueueProjectCapture(formalDestination: url).waitUntilReady()
            _ = try f.controller.writeTiledCapture(capture, to: url, recordsVersionBackup: false)
        }
        #expect(f.metal.workingResourceBudget.reservedBytes == 0)
        let stager = ProjectOpenTextureStager(metal: f.metal, serializer: f.serializer)
        let cancel = WorkCancellation()
        let context = ProjectReadContext(cancellation: cancel) { progress in
            if progress.phase == .layers { cancel.cancel() }
        }
        #expect(throws: CancellationError.self) {
            try f.controller.openProject(from: url, context: context, stager: stager)
        }
        do {
            let database = try ProjectTileDatabase(url, writing: true)
            try database.execute("UPDATE assets SET bytes=zeroblob(length(bytes)) WHERE length(name)=64")
        }
        #expect(throws: (any Error).self) { try f.controller.openProject(from: url, stager: stager) }
        #expect(f.metal.workingResourceBudget.reservedBytes == 0)
    }

    @Test func tiledSaveReadsOnlyDirtyEdgeAndMaskTilesAndCanResumeAfterReopen() throws {
        let size = CanvasSize(width: 2051, height: 2048)
        for format in [ArtPixelFormat.rgba8, .rgba16Float] {
            let f = try fixture(format: format, size: size)
            defer { try? FileManager.default.removeItem(at: f.root) }
            let url = f.root.appendingPathComponent("edge.artflex")
            func capture() throws -> FrozenProjectCapture {
                try f.controller.enqueueProjectCapture(formalDestination: url).waitUntilReady()
            }
            func save() throws -> ProjectTileWriteStatistics {
                let result = try f.controller.writeTiledCapture(capture(), to: url, recordsVersionBackup: false)
                return try #require(result.tileWork)
            }

            let first = try save()
            #expect(first.changedTileCount > 2)
            #expect(ProjectTileDatabase.recognizes(url))
            let initial = try f.controller.openProject(from: url)
            let id = f.workspace.state.document.activeLayerID
            let surface = try #require(f.surfaces.surfaceID(for: id))
            let region = PixelRegion(originX: 2049, originY: 89, width: 1, height: 1)
            let texture = try #require(f.surfaces.writableTexture(for: surface, region: region))
            let encoding = format.encoding
            let bytes = Data(repeating: 0x37, count: encoding.bytesPerPixel)
            let pixel = LayerTextureSnapshot(width: 1, height: 1, bytesPerRow: bytes.count, pixelData: bytes, encoding: encoding)
            try f.serializer.restore(snapshot: pixel, into: texture, destinationX: region.originX, destinationY: region.originY)
            let work = try save()
            #expect(work.changedTileCount == 1)
            #expect(work.pixelBytesRead == 3 * 512 * encoding.bytesPerPixel)
            #expect(work.compressedPixelBytesWritten > 0)
            let reopened = try f.controller.openProject(from: url)
            #expect(reopened.layerSnapshots == (try f.controller.captureProjectPayload()).package.layerSnapshots)
            #expect(initial.layerSnapshots != reopened.layerSnapshots)

            // Simulate installing the actual reopened pixels on fresh surfaces/journal epochs.
            f.surfaces.reset()
            f.surfaces.prepareTextures(for: reopened.workspace.document, metal: f.metal)
            for layer in reopened.layerSnapshots {
                let target = layer.resourceKind == .mask ? f.surfaces.maskTexture(for: layer.layerID) :
                    f.surfaces.surfaceID(for: layer.layerID).flatMap(f.surfaces.texture(for:))
                try f.serializer.restore(snapshot: layer.texture, into: #require(target))
            }
            f.controller.didInstallProject(reopened)
            f.workspace.updateDocument { $0.metadata.name = "metadata only" }
            #expect(try save().pixelBytesRead == 0)
            let maskID = try #require(f.workspace.state.document.paintLayers.first(where: { $0.mask != nil })?.id)
            f.surfaces.editMask(for: maskID) { texture in
                let mask = LayerTextureSnapshot(width: 1, height: 1, bytesPerRow: 1, pixelData: Data([37]), encoding: .grayscale8)
                do { try f.serializer.restore(snapshot: mask, into: texture, destinationX: 2049, destinationY: 10) }
                catch { Issue.record(error); return nil }
                return .init(originX: 2049, originY: 10, width: 1, height: 1)
            }
            let maskWork = try save()
            #expect(maskWork.changedTileCount == 1)
            #expect(maskWork.pixelBytesRead == 3 * 512)
            #expect(try f.controller.openProject(from: url).layerSnapshots == f.controller.captureProjectPayload().package.layerSnapshots)
        }
    }

#if DEBUG
    @Test func outOfSpaceDuringTileWritePreservesFileAndAllowsRetry() throws {
        let f = try fixture(size: .init(width: 2048, height: 2048))
        defer { try? FileManager.default.removeItem(at: f.root) }
        let url = f.root.appendingPathComponent("retry.artflex")
        func capture() throws -> FrozenProjectCapture {
            try f.controller.enqueueProjectCapture(formalDestination: url).waitUntilReady()
        }
        _ = try f.controller.writeTiledCapture(capture(), to: url, recordsVersionBackup: false)
        let before = try Data(contentsOf: url)
        let id = f.workspace.state.document.activeLayerID
        let surface = try #require(f.surfaces.surfaceID(for: id))
        let area = PixelRegion(originX: 0, originY: 0, width: 256, height: 256)
        let texture = try #require(f.surfaces.writableTexture(for: surface, region: area))
        // A deterministic noisy tile needs extra database pages even when the
        // existing project can be cloned. Limit only this save's staging file.
        var seed: UInt64 = 91827
        let bytes = Data((0..<(256 * 256 * 4)).map { _ -> UInt8 in
            seed = seed &* 6364136223846793005 &+ 1
            return UInt8(seed >> 56)
        })
        let patch = LayerTextureSnapshot(width: 256, height: 256, bytesPerRow: 1024, pixelData: bytes,
                                         encoding: .premultipliedBGRA8SRGB)
        try f.serializer.restore(snapshot: patch, into: texture)
        let pending = try capture()
        let names = try FileManager.default.contentsOfDirectory(atPath: f.root.path).sorted()
        do {
            _ = try ProjectTileDatabase.$testMaximumPages.withValue(1) {
                try f.controller.writeTiledCapture(pending, to: url, recordsVersionBackup: false)
            }
            Issue.record("Expected SQLITE_FULL from the staging database")
        } catch {
            #expect((error as? CocoaError)?.code == .fileWriteOutOfSpace)
        }
        let unchanged = try Data(contentsOf: url) == before
        #expect(unchanged)
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.root.path).sorted() == names)
        let old = try f.controller.openProject(from: url)
        let layer = try #require(old.layerSnapshots.first { $0.layerID == id && $0.resourceKind == .content })
        #expect(layer.texture.pixelData.prefix(1024).allSatisfy { $0 == 0 })
        _ = try f.controller.writeTiledCapture(pending, to: url, recordsVersionBackup: false)
        let saved = try f.controller.openProject(from: url)
        let matches = try saved.layerSnapshots == f.controller.captureProjectPayload().package.layerSnapshots
        #expect(matches)
    }
#endif

    @Test func tiledWriteHonorsRevisionCancellationAndRetainsLastGoodFile() throws {
        let f = try fixture(size: .init(width: 2048, height: 2048))
        defer { try? FileManager.default.removeItem(at: f.root) }
        let url = f.root.appendingPathComponent("safe.artflex")
        func capture() throws -> FrozenProjectCapture {
            try f.controller.enqueueProjectCapture(formalDestination: url).waitUntilReady()
        }
        _ = try f.controller.writeTiledCapture(capture(), to: url, recordsVersionBackup: false)
        let before = try Data(contentsOf: url)
        let pending = try capture()
        let context = ProjectReadContext()
        context.cancellation.cancel()
        #expect(throws: (any Error).self) {
            try f.controller.writeTiledCapture(pending, to: url, context: context, recordsVersionBackup: false)
        }
        #expect(throws: (any Error).self) {
            try f.controller.writeTiledCapture(pending, to: url, expectedFileRevision: .init(entries: []), recordsVersionBackup: false)
        }
        #expect(try Data(contentsOf: url) == before)
        let cancellation = WorkCancellation()
        let inProgress = ProjectReadContext(cancellation: cancellation) {
            if $0.phase == .writing { cancellation.cancel() }
        }
        #expect(throws: (any Error).self) {
            try f.controller.writeTiledCapture(pending, to: url, context: inProgress, recordsVersionBackup: false)
        }
        #expect(try Data(contentsOf: url) == before)
        let copy = f.root.appendingPathComponent("standalone.artflex")
        _ = try f.controller.writeTiledCapture(pending, to: copy, recordsVersionBackup: false)
        try FileManager.default.removeItem(at: url)
        #expect(try f.controller.openProject(from: copy).layerSnapshots == f.controller.captureProjectPayload().package.layerSnapshots)
        do {
            let database = try ProjectTileDatabase(copy, writing: true)
            try database.execute("UPDATE assets SET bytes=zeroblob(length(bytes)) WHERE length(name)=64")
        }
        #expect(throws: (any Error).self) { try f.controller.openProject(from: copy) }
    }

    @Test func savedTileJournalsDistinguishTwoEditsAtTheSameBranchRevision() {
        let size = CanvasSize(width: 2048, height: 2048)
        let original = LayerChangeJournal()
        var saved = original
        var current = original
        saved.mark(.init(originX: 0, originY: 0, width: 1, height: 1), canvasSize: size)
        current.mark(.init(originX: 600, originY: 0, width: 1, height: 1), canvasSize: size)
        #expect(saved.cursor == current.cursor)
        #expect(current.changedRegions(comparedTo: saved, canvasSize: size).map(\.originX) == [0, 512])
        #expect(current.changedRegions(comparedTo: current, canvasSize: size).isEmpty)
        var alternate = original
        alternate.mark(.init(originX: 5, originY: 5, width: 1, height: 1), canvasSize: size)
        #expect(saved.changedRegions(comparedTo: alternate, canvasSize: size).count == 1)
    }

    @Test func zeroCacheBudgetFallsBackToFreshCapture() throws {
        let f = try fixture(cacheBytes: 0)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let first = try f.controller.enqueueProjectCapture().waitUntilReady()
        _ = try f.controller.materializeProjectPayload(from: first, reuseEncodedLayers: true)
        #expect(f.controller.cachedSaveResourceByteCount == 0)
        #expect(try f.controller.enqueueProjectCapture().waitUntilReady().reusedLayerResources.isEmpty)
    }

    @Test func queuedRegionReadbackFreezesPixelsAndSharesOneResult() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let layerID = f.workspace.state.document.activeLayerID
        let id = try #require(f.surfaces.surfaceID(for: layerID))
        let region = PixelRegion(originX: 7, originY: 9, width: 3, height: 4)
        let texture = try #require(f.surfaces.writableTexture(for: id, region: region))
        let original = LayerTextureSnapshot(width: 3, height: 4, bytesPerRow: 12,
                                            pixelData: Data(repeating: 99, count: 48))
        try f.serializer.restore(snapshot: original, into: texture, destinationX: 7, destinationY: 9)
        let read = try f.serializer.enqueueRegionSnapshots([.init(texture: texture,
            originX: 7, originY: 9, width: 3, height: 4)])
        try f.serializer.restore(snapshot: .init(width: 3, height: 4, bytesPerRow: 12,
            pixelData: Data(count: 48)), into: texture, destinationX: 7, destinationY: 9)
        #expect(try read.read() == [original])
        #expect(read.isReady)
        #expect(try read.read() == [original])
    }

    @Test func queuedRecoveryFreezeRetainsOldPixelsAcrossLaterWritesAndRejectsFailedCopy() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let expected = try f.controller.captureProjectPayload().package.layerSnapshots
        let queued = try f.controller.enqueueIncrementalRecovery()
        let layerID = f.workspace.state.document.activeLayerID
        let surfaceID = try #require(f.surfaces.surfaceID(for: layerID))
        let live = try #require(f.surfaces.writableTexture(for: surfaceID, region: nil))
        try f.serializer.restore(snapshot: .init(width: 1, height: 1, bytesPerRow: 4,
            pixelData: Data(repeating: 255, count: 4)), into: live, destinationX: 0, destinationY: 0)
        let capture = try queued.waitUntilReady()
        let stage = try f.controller.makeRecoveryStagingURL()
        try f.controller.writeIncrementalRecovery(capture, to: stage)
        try f.controller.installRecoveryProject(from: stage)
        #expect(try f.controller.openProject(from: f.controller.recoveryProjectURL).layerSnapshots == expected)
        f.serializer.debugRejectsDeferredCloneCompletion = true
        f.controller.invalidateIncrementalRecoveryBase()
        let failed = try f.controller.enqueueIncrementalRecovery()
        #expect(throws: (any Error).self) { try failed.waitUntilReady() }
        #expect(try f.controller.openProject(from: f.controller.recoveryProjectURL).layerSnapshots == expected)
    }

    @Test func reusedEncodedCorruptionCannotReplaceLastGoodProject() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let payload = try f.controller.materializeProjectPayload(from: f.controller.freezeProjectCapture(), reuseEncodedLayers: true)
        let destination = f.root.appendingPathComponent("test.artflex")
        try f.controller.writeCapturedProject(payload, to: destination, recordsVersionBackup: false)
        let before = try Data(contentsOf: destination)
        var corrupt = payload
        corrupt.encodedLayerResources[0].compressedPixels[0] ^= 0xff
        #expect(throws: (any Error).self) {
            try f.controller.writeCapturedProject(corrupt, to: destination, recordsVersionBackup: false)
        }
        #expect(try Data(contentsOf: destination) == before)

        let directory = f.root.appendingPathComponent("directory-package", isDirectory: true)
        let writer = ProjectArchiveV2Writer()
        try writer.write(payload, to: directory)
        let manifestURL = directory.appendingPathComponent(ProjectArchiveV2Manifest.manifestFilename)
        let manifestBefore = try Data(contentsOf: manifestURL)
        #expect(throws: (any Error).self) { try writer.write(corrupt, to: directory) }
        #expect(try Data(contentsOf: manifestURL) == manifestBefore)
        try ProjectArchiveV2Reader().validateArchive(at: directory)
    }

    @Test func replacementWithSameLayerIDsDoesNotReusePriorDocumentPixels() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        _ = try f.controller.materializeProjectPayload(from: f.controller.freezeProjectCapture(), reuseEncodedLayers: true)
        #expect(try f.controller.enqueueProjectCapture().waitUntilReady().layerResources.isEmpty)
        f.surfaces.reset()
        f.surfaces.prepareTextures(for: f.workspace.state.document, metal: f.metal)
        #expect(try f.controller.enqueueProjectCapture().waitUntilReady().reusedLayerResources.isEmpty)
    }

    @Test func changedSourceDuringOpenIsRejectedAfterSingleExtraction() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let expected = try f.controller.captureProjectPayload()
        let file = f.root.appendingPathComponent("open.artflex")
        try f.controller.writeCapturedProject(expected, to: file, recordsVersionBackup: false)
        var preflightCount = 0
        let unchanged = f.workspace.state
        #expect(throws: (any Error).self) {
            try f.controller.openProject(from: file) { _ in
                preflightCount += 1
                try FileManager.default.removeItem(at: file)
            }
        }
        #expect(preflightCount == 1)
        #expect(f.workspace.state == unchanged)
    }
}
