import Foundation
import Metal

/// Canonical runtime description shared by on-screen and off-screen canvas composition.
/// It deliberately resolves document hierarchy before platform renderers see the inputs.
struct CanvasCompositeInputPlan {
    struct Entry {
        let layerID: LayerID
        let input: CanvasLayerCompositeInput
        let resources: [LayerResourceKey]
    }

    let entries: [Entry]

    var inputs: [CanvasLayerCompositeInput] {
        entries.map(\.input)
    }

    static func make(
        document: ArtDocument,
        orderedLayers: [LayerRecord]? = nil,
        textureForLayer: (LayerID) -> MTLTexture?,
        enabledMaskTextureForLayer: (LayerID) -> MTLTexture?
    ) throws -> CanvasCompositeInputPlan {
        let states = document.effectiveLayerStates()
        var visibleByID: [LayerID: LayerRecord] = [:]
        var visibleLayers: [LayerRecord] = []
        for layer in document.layers where layer.isPaintLayer && states[layer.id]?.isVisible == true {
            // A clip base always precedes the layer it clips. A hidden base also hides
            // any clips that depend on that layer further up the stack.
            if let baseID = layer.clipTargetLayerID, visibleByID[baseID] == nil { continue }
            visibleByID[layer.id] = layer
            visibleLayers.append(layer)
        }

        struct Resources {
            let texture: MTLTexture
            let mask: MTLTexture?
            let keys: [LayerResourceKey]
        }
        var resolved: [LayerID: Resources] = [:]
        func resources(for layer: LayerRecord) throws -> Resources {
            if let existing = resolved[layer.id] { return existing }
            guard let texture = textureForLayer(layer.id) else {
                throw CanvasResourceError(message: "无法读取图层“\(layer.name)”的像素")
            }
            var mask: MTLTexture?
            var keys = [LayerResourceKey(layerID: layer.id, kind: .content)]
            if layer.mask?.isEnabled == true {
                guard let enabled = enabledMaskTextureForLayer(layer.id),
                      enabled.width == texture.width, enabled.height == texture.height,
                      enabled.pixelFormat == .r8Unorm else {
                    throw CanvasResourceError(message: "无法读取图层“\(layer.name)”的有效蒙版")
                }
                mask = enabled
                keys.append(.init(layerID: layer.id, kind: .mask))
            }
            let result = Resources(texture: texture, mask: mask, keys: keys)
            resolved[layer.id] = result
            return result
        }

        let entries = try (orderedLayers ?? visibleLayers).compactMap { requested -> Entry? in
            guard let layer = visibleByID[requested.id], let state = states[layer.id] else { return nil }
            let own = try resources(for: layer)
            let clip = try layer.clipTargetLayerID.flatMap { visibleByID[$0] }.map { try resources(for: $0) }
            return Entry(
                layerID: layer.id,
                input: CanvasLayerCompositeInput(
                    texture: own.texture,
                    opacity: state.opacity,
                    blendMode: layer.blendMode,
                    clipMaskTexture: clip?.texture,
                    clipLayerMaskTexture: clip?.mask,
                    layerMaskTexture: own.mask,
                    curveAdjustmentLUTs: layer.adjustment?.curveLUTs
                ),
                resources: own.keys + (clip?.keys ?? [])
            )
        }
        return CanvasCompositeInputPlan(entries: entries)
    }
}
