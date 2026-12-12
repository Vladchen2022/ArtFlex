import Foundation

struct LayerSubsetImport {
    var document: ArtDocument
    var importedLayerIDs: Set<LayerID>
    var snapshots: [LayerHistorySnapshot]

    static func includedLayerIDs(in source: ArtDocument, selected: Set<LayerID>) -> Set<LayerID> {
        LayerHierarchy(source.layers).importSelection(selected)
    }

    static func prepare(source: ProjectArchivePayload, selected: Set<LayerID>, destination: ArtDocument, name: String) throws -> Self {
        guard source.package.document.colorStandard == destination.colorStandard else {
            throw CanvasResourceError(message: "来源与目标的颜色精度或工作色彩空间不同，请先统一后再复制")
        }
        let hierarchy = LayerHierarchy(source.package.document.layers)
        guard hierarchy.indices.count == hierarchy.layers.count else {
            throw CanvasResourceError(message: "来源工程存在重复的图层标识")
        }
        let included = hierarchy.importSelection(selected)
        guard !included.isEmpty else { throw CanvasResourceError(message: "请至少选择一个图层") }
        let source = try LayerImportCanvasAdapter.adapt(source, included: included, to: destination.canvasSize)
        let sourceDocument = source.package.document
        let ids = Dictionary(uniqueKeysWithValues: included.map { ($0, LayerID()) })
        let group = LayerRecord(id: LayerID(), name: name, kind: .group, isVisible: true, isLocked: false, locksTransparentPixels: false, opacity: 1)
        var document = destination
        document.layers.append(group)
        for layer in sourceDocument.layers {
            guard let newID = ids[layer.id] else { continue }
            let baked = layer.bakedGroupOpacities?.reduce(into: [LayerID: Float]()) { result, entry in
                if let remappedID = ids[entry.key] { result[remappedID] = entry.value }
            }
            document.layers.append(.init(id: newID, name: layer.name, kind: layer.kind,
                parentID: layer.parentID.flatMap { ids[$0] } ?? group.id, isVisible: layer.isVisible, isLocked: layer.isLocked,
                locksTransparentPixels: layer.locksTransparentPixels, opacity: layer.opacity,
                bakedGroupOpacities: baked?.isEmpty == false ? baked : nil, blendMode: layer.blendMode,
                clipTargetLayerID: layer.clipTargetLayerID.flatMap { ids[$0] }, isReference: layer.isReference,
                mask: layer.mask, adjustment: layer.adjustment, editableContent: layer.editableContent))
        }
        let snapshots = source.package.layerSnapshots.compactMap { snapshot -> LayerHistorySnapshot? in
            guard let id = ids[snapshot.layerID] else { return nil }
            var copy = snapshot; copy.layerID = id; return copy
        }
        if let sourceRetention = sourceDocument.cropRetention {
            var retention = destination.cropRetention ?? .init(fullBounds: .init(originX: 0, originY: 0,
                width: destination.canvasSize.width, height: destination.canvasSize.height), tiles: [])
            retention.fullBounds = retention.fullBounds.union(sourceRetention.fullBounds)
            retention.tiles += sourceRetention.tiles.compactMap { tile in
                guard let id = ids[tile.key.layerID] else { return nil }
                var copy = tile; copy.key.layerID = id; return copy
            }
            document.cropRetention = try retention.validated(for: document)
        }
        let fallback = sourceDocument.layers.last { included.contains($0.id) && $0.isPaintLayer && !$0.isAdjustmentLayer }
        let active = sourceDocument.layer(sourceDocument.activeLayerID).flatMap { $0.isPaintLayer ? ids[$0.id] : nil }
        document.activeLayerID = active ?? fallback.flatMap { ids[$0.id] } ?? destination.activeLayerID
        return .init(document: document, importedLayerIDs: Set(ids.values), snapshots: snapshots)
    }
}
