import Foundation

/// Resolves the render input separately from the topology published on success.
/// Existing groups apply opacity to each child. The flattened texture therefore
/// already contains their contribution, even when it remains inside the group.
struct LayerMergeDownPlan {
    let documentToComposite: ArtDocument
    let bakedGroupOpacities: [LayerID: Float]?

    init(document: ArtDocument, context: MergeDownContext) throws {
        var compositingDocument = document
        let indices = Dictionary(document.layers.enumerated().map { ($0.element.id, $0.offset) },
                                 uniquingKeysWith: { first, _ in first })
        var groupID = context.destination.parentID
        var visitedGroups = Set<LayerID>()
        var baked: [LayerID: Float] = [:]
        var hasZeroOpacityGroup = false
        while let id = groupID {
            guard visitedGroups.insert(id).inserted, let index = indices[id],
                  document.layers[index].isGroup else {
                throw CanvasResourceError(message: "图层组关系无效，无法合并")
            }
            let group = document.layers[index]
            groupID = group.parentID
            compositingDocument.layers[index].isVisible = true
            if group.opacity == 0 {
                // Preserve the underlying drawing so raising a zero-opacity group
                // after merging reveals it instead of a permanently blank layer.
                compositingDocument.layers[index].opacity = 1
                hasZeroOpacityGroup = true
            } else if group.opacity > 0 && group.opacity < 1 {
                baked[id] = group.opacity
            }
        }

        if hasZeroOpacityGroup || !baked.isEmpty {
            try Self.validateBackdrop(in: compositingDocument, context: context, indices: indices)
        }
        documentToComposite = compositingDocument
        bakedGroupOpacities = baked.isEmpty ? nil : baked
    }

    private static func validateBackdrop(
        in document: ArtDocument, context: MergeDownContext, indices: [LayerID: Int]
    ) throws {
        guard let lower = indices[context.destination.id], let upper = indices[context.source.id], lower < upper else {
            throw CanvasResourceError(message: "找不到要合并的图层")
        }
        let states = document.effectiveLayerStates()
        let affectsComposite: (LayerRecord) -> Bool = { layer in
            guard layer.isPaintLayer, let state = states[layer.id] else { return false }
            return state.isVisible && state.opacity > 0
        }
        let pair = [context.destination, context.source]
        let ids = Set(pair.map(\.id))
        if document.layers[(lower + 1)..<upper].contains(where: affectsComposite) {
            throw CanvasResourceError(message: "两个图层之间还有可见内容，向下合并会改变画面。请调整图层顺序或合并可见图层")
        }
        if pair.contains(where: { affectsComposite($0) && ($0.blendMode != .normal || $0.isAdjustmentLayer) }),
           document.layers[..<lower].contains(where: affectsComposite) {
            throw CanvasResourceError(message: "图层的混合或调整依赖下方内容。请合并可见图层以保留画面")
        }
        if document.layers.contains(where: { layer in
            !ids.contains(layer.id) && layer.clipTargetLayerID.map(ids.contains) == true
        }) {
            throw CanvasResourceError(message: "其他图层仍在使用这两个图层作为剪贴基底。请先处理剪贴关系或合并可见图层")
        }
    }
}
