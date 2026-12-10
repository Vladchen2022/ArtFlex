import Foundation
import Metal

/// Owns a private candidate document and surface set. Discarding preparation cannot
/// mutate the live pixels, topology, or history; publication is one main-actor boundary.
final class LayerDocumentPreparation {
    var document: ArtDocument
    let surfaces: StageOneLayerSurfaceStore
    private let metal: MetalDeviceContext

    init(document: ArtDocument, source: StageOneLayerSurfaceStore, metal: MetalDeviceContext) throws {
        self.document = document; self.metal = metal
        surfaces = try LayerSurfaceTransfer.share(document: document, source: source)
    }

    func addLayer(named name: String? = nil) throws -> LayerID {
        let id = document.addLayer(named: name).id
        try surfaces.requireTextures(for: document, metal: metal)
        return id
    }

    func duplicateActiveLayer() throws -> LayerID {
        let sourceID = document.activeLayerID
        guard let layer = document.duplicateActiveLayer() else { throw CanvasResourceError(message: "当前图层不能复制") }
        try surfaces.shareLayerResources(from: sourceID, to: layer.id, document: document)
        try surfaces.requireTextures(for: document, metal: metal)
        return layer.id
    }

    func addMask(to layerID: LayerID, revealsAll: Bool) throws {
        guard let index = document.layers.firstIndex(where: { $0.id == layerID && $0.isPaintLayer && $0.mask == nil }) else {
            throw CanvasResourceError(message: "当前图层不能添加蒙版")
        }
        document.cropRetention = try RetainedCropLayerOperations.mask(document: document, layerID: layerID, fill: revealsAll ? 255 : 0)
        document.layers[index].mask = LayerMaskDescriptor(isEnabled: true)
        try surfaces.requireTextures(for: document, metal: metal)
        guard revealsAll || surfaces.fillMaskTexture(for: layerID, value: 0, metal: metal) else {
            throw CanvasResourceError(message: "无法初始化图层蒙版；画稿未改变")
        }
    }

    func writableTexture(for layerID: LayerID) throws -> MTLTexture {
        guard let id = surfaces.surfaceID(for: layerID), let texture = surfaces.texture(for: id) else {
            throw CanvasResourceError(message: "无法准备图层像素；画稿未改变")
        }
        return texture
    }

    /// Fits a larger saved snapshot on an unpublished layer, preserving its original pixels in the shelf.
    func restoreFittedSnapshot(_ snapshot: LayerTextureSnapshot, into target: MTLTexture,
                               serializer: LayerTextureSerializer, presenter: StageOneCanvasPresenter) throws {
        let canvas = document.canvasSize
        guard let source = surfaces.makeTexture(width: snapshot.width, height: snapshot.height,
            pixelFormat: snapshot.encoding.metalPixelFormat, metal: metal) else {
            throw CanvasResourceError(message: "无法分配快照所需的纹理")
        }
        try serializer.restore(snapshot: snapshot, into: source)
        let scale = min(Double(canvas.width) / Double(snapshot.width), Double(canvas.height) / Double(snapshot.height))
        let width = max(1, (Double(snapshot.width) * scale).rounded())
        let height = max(1, (Double(snapshot.height) * scale).rounded())
        let bounds = CanvasRect(origin: .init(x: floor((Double(canvas.width) - width) / 2),
                                             y: floor((Double(canvas.height) - height) / 2)),
                                size: .init(x: width, y: height))
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
        guard let command = metal.commandQueue.makeCommandBuffer(),
              presenter.encodePreview(texture: source, opacity: 1, canvasSize: canvas, bounds: bounds,
                preview: .identity, into: pass, commandBuffer: command) else {
            throw CanvasResourceError(message: "无法准备快照图层")
        }
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed else { throw CanvasResourceError(message: "快照缩放未完成") }
    }
}
