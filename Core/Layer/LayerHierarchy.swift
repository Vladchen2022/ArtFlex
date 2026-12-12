/// Short-lived index over one immutable document snapshot. The order in each
/// bucket is the document's original bottom-to-top order.
struct LayerHierarchy {
    let layers: [LayerRecord]
    let indices: [LayerID: Int]
    private let children: [LayerID?: [Int]]

    init(_ layers: [LayerRecord]) {
        self.layers = layers
        indices = Self.index(layers)
        children = Dictionary(grouping: layers.indices) { layers[$0].parentID }
    }

    static func index(_ layers: [LayerRecord]) -> [LayerID: Int] {
        Dictionary(layers.indices.lazy.map { (layers[$0].id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    func includingDescendants(_ selected: Set<LayerID>) -> Set<LayerID> {
        var result = selected.filter { indices[$0] != nil }
        var stack = result.filter { id in indices[id].map { layers[$0].isGroup } == true }
        while let id = stack.popFirst() {
            for i in children[id] ?? [] where result.insert(layers[i].id).inserted && layers[i].isGroup {
                stack.insert(layers[i].id)
            }
        }
        return result
    }

    func importSelection(_ selected: Set<LayerID>) -> Set<LayerID> {
        // Only explicit group selections pull in siblings. Ancestors required
        // for structure do not select the rest of their contents.
        var included = includingDescendants(selected)
        var pending = included.compactMap { indices[$0] }
        var scanned: [LayerID?: Int] = [:]
        func include(_ id: LayerID?) {
            if let id, let i = indices[id], included.insert(id).inserted { pending.append(i) }
        }
        while let i = pending.popLast() {
            let layer = layers[i]
            include(layer.parentID)
            include(layer.clipTargetLayerID)
            if layer.isAdjustmentLayer, let siblings = children[layer.parentID] {
                var start = scanned[layer.parentID, default: 0]
                while start < siblings.count && siblings[start] < i {
                    include(layers[siblings[start]].id)
                    start += 1
                }
                scanned[layer.parentID] = start
            }
        }
        return included
    }

    struct Row {
        let layer: LayerRecord
        let depth: Int
        let childCount: Int
    }

    func rows(collapsed: Set<LayerID>) -> [Row] {
        var result: [Row] = []
        var visited = Set<LayerID>()
        var stack: [(Int, Int?)] = (children[nil] ?? []).map { ($0, 0) }
        func drain() {
            while let (i, depth) = stack.popLast() {
                let layer = layers[i]
                guard visited.insert(layer.id).inserted else { continue }
                let members = layer.isGroup ? children[layer.id] ?? [] : []
                if let depth { result.append(Row(layer: layer, depth: depth, childCount: members.count)) }
                // Hidden children must still be visited, or orphan recovery will expose them.
                let next = collapsed.contains(layer.id) ? nil : depth.map { $0 + 1 }
                for child in members { stack.append((child, next)) }
            }
        }
        drain()
        for i in layers.indices.reversed() where !visited.contains(layers[i].id) {
            stack.append((i, 0))
            drain()
        }
        return result
    }
}

/// Clipping bases precede their dependents. One pass resolves the whole chain
/// for the renderer, eyedropper, reference fills and destructive merges.
struct VisibleLayerStack {
    let states: [LayerID: EffectiveLayerState]
    private(set) var byID: [LayerID: LayerRecord] = [:]
    private(set) var layers: [LayerRecord] = []

    init(_ document: ArtDocument) {
        states = document.effectiveLayerStates()
        for layer in document.layers where layer.isPaintLayer && states[layer.id]?.isVisible == true {
            if let base = layer.clipTargetLayerID, byID[base] == nil { continue }
            byID[layer.id] = layer
            layers.append(layer)
        }
    }
}
