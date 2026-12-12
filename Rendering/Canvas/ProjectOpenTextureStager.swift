import Foundation
import Metal

struct PreparedProjectTextures: Sendable {
    struct Layer: Sendable {
        let key: LayerResourceKey
        let pixels: StageOneLayerSurfaceStore.FrozenRead
        var texture: MTLTexture { pixels.texture }
        var layerID: LayerID { key.layerID }
        var resourceKind: LayerHistoryResourceKind { key.kind }
    }
    let textures: [Layer]

    /// Only adopt the new store after the entire layer tree and its masks
    /// have passed validation. A failed open leaves the old editor untouched.
    func makeStore(for document: ArtDocument, metal: MetalDeviceContext,
                   sparse: Bool) throws -> StageOneLayerSurfaceStore {
        let store = StageOneLayerSurfaceStore(usesSparseStorage: sparse)
        let paints = document.paintLayers
        var expected = Set(paints.map { LayerResourceKey(layerID: $0.id, kind: .content) })
        guard !paints.isEmpty, expected.count == paints.count else { throw CocoaError(.fileReadCorruptFile) }
        for layer in paints where layer.mask != nil {
            expected.insert(.init(layerID: layer.id, kind: .mask))
        }
        _ = store.surfaceRecords(for: document)
        for layer in textures {
            let format: MTLPixelFormat = layer.resourceKind == .mask ? .r8Unorm : document.colorStandard.pixelFormat.encoding.metalPixelFormat
            guard expected.remove(layer.key) != nil, layer.texture.device.registryID == metal.device.registryID,
                  layer.texture.width == document.canvasSize.width, layer.texture.height == document.canvasSize.height,
                  layer.texture.pixelFormat == format else { throw CocoaError(.fileReadCorruptFile) }
            store.installFrozenResource(layer.pixels, for: layer.key)
        }
        guard expected.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        try store.requireTextures(for: document, metal: metal)
        return store
    }
}

/// Background staging owns fresh textures exclusively until the document replacement commits.
final class ProjectOpenTextureStager: @unchecked Sendable {
    private let metal: MetalDeviceContext
    private let serializer: LayerTextureSerializer
    private let sparse: Bool
    static let uploadBatchBytes = 8 * 1024 * 1024

    init(metal: MetalDeviceContext, serializer: LayerTextureSerializer, sparse: Bool = true) {
        self.metal = metal
        self.serializer = serializer
        self.sparse = sparse
    }

    func prepare(_ opened: OpenProjectResult, context: ProjectReadContext) throws -> PreparedProjectTextures {
        let size = opened.workspace.document.canvasSize
        context.report(.uploading, total: opened.layerSnapshots.count)
        let layers = try opened.layerSnapshots.enumerated().map { index, snapshot in
            let layer = try prepare(snapshot, canvas: size, context: context)
            context.report(.uploading, completed: index + 1, total: opened.layerSnapshots.count)
            return layer
        }
        return .init(textures: layers)
    }

    func prepare(_ snapshot: LayerHistorySnapshot, canvas size: CanvasSize, context: ProjectReadContext) throws
        -> PreparedProjectTextures.Layer {
        try context.check()
        let reservation = try reserve(size, encoding: snapshot.texture.encoding)
        defer { withExtendedLifetime(reservation) {} }
        let pixels: StageOneLayerSurfaceStore.FrozenRead
        if snapshot.coversFullCanvas(size) {
            pixels = try StageOneLayerSurfaceStore(usesSparseStorage: sparse)
                .prepareSnapshotResource(snapshot.texture, metal: metal)
        } else {
            pixels = .init(prepared: try dense(size, encoding: snapshot.texture.encoding,
                                               clear: snapshot.resourceKind == .mask ? 1 : 0))
        }
        try context.check()
        try serializer.restore(snapshot: snapshot.texture, into: pixels.texture,
                               destinationX: snapshot.originX, destinationY: snapshot.originY)
        try context.check()
        return .init(key: .init(layerID: snapshot.layerID, kind: snapshot.resourceKind), pixels: pixels)
    }

    private func reserve(_ size: CanvasSize, encoding: CanvasPixelEncoding) throws -> WorkingResourceBudget.Reservation {
        let (pixels, overflow) = size.width.multipliedReportingOverflow(by: size.height)
        let (bytes, exceeds) = pixels.multipliedReportingOverflow(by: encoding.bytesPerPixel)
        guard size.width > 0, size.height > 0, !overflow, !exceeds else { throw CocoaError(.fileReadCorruptFile) }
        return try metal.workingResourceBudget.reserve(bytes: bytes, residentBytes: metal.device.currentAllocatedSize)
    }

    private func dense(_ size: CanvasSize, encoding: CanvasPixelEncoding, clear: Double) throws -> MTLTexture {
        guard let texture = StageOneLayerSurfaceStore().makeTexture(width: size.width, height: size.height,
            pixelFormat: encoding.metalPixelFormat, metal: metal) else {
            throw CanvasResourceError(message: "无法为工程准备图层，当前画稿未改变")
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColorMake(clear, clear, clear, clear)
        guard let command = metal.commandQueue.makeCommandBuffer(), let encoder = command.makeRenderCommandEncoder(descriptor: pass) else {
            throw CanvasResourceError(message: "无法清理工程图层")
        }
        encoder.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed else { throw CanvasResourceError(message: "工程图层初始化失败") }
        return texture
    }

    /// Decode each validated tile once. Defer allocation until we know whether
    /// the nonzero payload fits one batch. Never build a full CPU layer here.
    func prepareTiles(_ resource: RecoveryResource, canvas size: CanvasSize, context: ProjectReadContext,
                      decode: (RecoveryTile) throws -> Data?) throws -> PreparedProjectTextures.Layer {
        try context.check()
        let encoding = resource.encoding
        let reservation = try reserve(size, encoding: encoding)
        defer { withExtendedLifetime(reservation) {} }
        let bpp = encoding.bytesPerPixel
        var target: StageOneLayerSurfaceStore.FrozenRead?
        var batch: [(PixelRegion, LayerTextureSnapshot)] = []
        var buffered = 0
        var peak = 0

        var layout = sparse ? SparsePixelLayout(size: size, encoding: encoding, metal: metal) : nil
        func allocate(last: Bool) throws -> StageOneLayerSurfaceStore.FrozenRead {
            if last, let layout, layout.prefersSparse {
                let layer = try SparseLayerTexture.initialized(size: size, format: encoding.metalPixelFormat,
                                                               tiles: layout.occupied, metal: metal)
                return .init(prepared: layer)
            }
            // Tiled masks cover the complete canvas. Every omitted tile was
            // verified as zero, including fully black mask tiles.
            return .init(prepared: try dense(size, encoding: encoding, clear: 0))
        }

        func upload(last: Bool) throws {
            try context.check()
            let output = try target ?? allocate(last: last)
            target = output
            try serializer.restoreBatch(batch.map { ($1, output.texture, $0.originX, $0.originY) })
            batch.removeAll(keepingCapacity: true)
            buffered = 0
        }

        for tile in resource.tiles {
            try context.check()
            guard let bytes = try decode(tile) else { continue }
            guard bytes.count == tile.byteCount, tile.byteCount <= Self.uploadBatchBytes else {
                throw CocoaError(.fileReadCorruptFile)
            }
            if buffered + bytes.count > Self.uploadBatchBytes { try upload(last: false) }
            let region = tile.region
            let part = LayerTextureSnapshot(width: region.width, height: region.height, bytesPerRow: region.width * bpp,
                                            pixelData: bytes, encoding: encoding)
            try layout?.include(part, x: region.originX, y: region.originY)
            batch.append((region, part))
            buffered += bytes.count
            peak = max(peak, buffered)
        }
        let multipleBatches = target != nil
        try upload(last: true)
        try context.check()
        guard let target else { throw CocoaError(.fileReadCorruptFile) }
        PerformanceAuditStore.shared.recordInt("ProjectOpen.tileBatchBytes", value: peak)
        // A sparse drawing can cross many archive tiles. Recover its compact
        // representation after the final batch while still on the open worker.
        if multipleBatches, let layout, layout.prefersSparse,
           let compact = try? SparseLayerTexture.copying(target.texture, tiles: layout.occupied, metal: metal) {
            try context.check()
            return .init(key: resource.key, pixels: .init(prepared: compact))
        }
        return .init(key: resource.key, pixels: target)
    }
}
