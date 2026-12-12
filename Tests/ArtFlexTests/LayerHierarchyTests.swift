import Foundation
import Testing
@testable import ArtFlex

struct LayerHierarchyTests {
    @Test func nestedCollapseNeverTurnsHiddenRowsIntoOrphans() {
        var doc = ArtDocument.stageOneDefault()
        let paint = doc.activeLayerID
        let inner = doc.addGroup(containing: [paint])
        let outer = doc.addGroup()
        let moved = doc.setParent([inner.id], groupID: outer.id)
        #expect(moved)
        let tree = LayerHierarchy(doc.layers)
        #expect(tree.rows(collapsed: []).map(\.depth) == [0, 1, 2, 0])
        #expect(tree.rows(collapsed: [inner.id]).map(\.depth) == [0, 1, 0])
        #expect(tree.rows(collapsed: [outer.id]).map(\.layer.id) == [outer.id, doc.layers[0].id])
        #expect(tree.rows(collapsed: [outer.id]).first?.childCount == 1)
        let cycle = doc.setParent([outer.id, paint], groupID: inner.id)
        #expect(!cycle)
        #expect(tree.layers == doc.layers)
        #expect(doc.removeLayers([LayerID()]).isEmpty)
        #expect(doc.removeLayers([inner.id, outer.id]) == [inner.id, outer.id, paint])
        #expect(doc.activeLayerID == doc.layers[0].id)
        #expect(doc.removeLayers([doc.activeLayerID]).isEmpty)
    }

    @Test func repairCutsOnlyBrokenEdgesAndTerminatesOnCycles() {
        var doc = ArtDocument.stageOneDefault()
        let paint = doc.activeLayerID
        let a = doc.addGroup(containing: [paint])
        let b = doc.addGroup()
        doc.layers[2].parentID = b.id
        doc.layers[3].parentID = a.id
        doc.layers[0].parentID = LayerID()
        #expect(LayerHierarchy(doc.layers).rows(collapsed: []).count == doc.layers.count)
        let invalid = doc.setParent([doc.layers[0].id], groupID: b.id)
        #expect(!invalid)
        doc.normalizeLayerHierarchy()
        #expect(doc.layer(paint)?.parentID == a.id)
        #expect(doc.layers[0].parentID == nil)
        #expect(doc.layers.suffix(2).filter { $0.parentID == nil }.count == 1)
        let once = doc
        doc.normalizeLayerHierarchy()
        #expect(doc == once)
    }

    @Test func insertionUsesEveryGapIncludingTheLastOne() {
        var doc = ArtDocument.stageOneDefault()
        _ = doc.addLayer()
        _ = doc.addLayer()
        let ids = Array(doc.layers.reversed().map(\.id))
        for i in ids.indices {
            for gap in 0...ids.count {
                var copy = doc
                var expected = ids
                expected.remove(at: i)
                expected.insert(ids[i], at: gap > i ? gap - 1 : gap)
                let changed = copy.moveLayer(ids[i], toDisplayInsertionIndex: gap)
                #expect(changed == (ids != expected))
                #expect(copy.layers.reversed().map(\.id) == expected)
            }
        }
    }

    @Test func importKeepsAncestorsWithoutSiblingsAndPreservesAdjustmentInputs() {
        var doc = ArtDocument.stageOneDefault()
        let base = doc.activeLayerID
        let adjustment = doc.addCurveAdjustmentLayer()
        let extra = doc.addLayer()
        let group = doc.addGroup(containing: [base, adjustment.id, extra.id])
        let index = LayerHierarchy(doc.layers)
        #expect(index.importSelection([adjustment.id]) == [base, adjustment.id, group.id])
        #expect(index.importSelection([group.id]) == [base, adjustment.id, extra.id, group.id])
    }

    @Test func mergeLeavesEntireHiddenClippingChainIntact() throws {
        var doc = ArtDocument.stageOneDefault()
        let base = doc.activeLayerID
        let mid = doc.addLayer()
        let top = doc.addLayer()
        let visible = doc.addLayer()
        doc.layers[2].clipTargetLayerID = base
        doc.layers[3].clipTargetLayerID = mid.id
        doc.setLayerVisibility(base, isVisible: false)
        let context = try #require(doc.mergeVisibleContext)
        #expect(context.visibleLayers.map(\.id) == [doc.layers[0].id, visible.id])
        let merged = doc.completeMergeVisible(using: context, mergedVisibility: true)
        #expect(merged)
        #expect(doc.layer(top.id)?.clipTargetLayerID == mid.id)
        #expect(doc.layer(mid.id)?.clipTargetLayerID == base)
        doc.setLayerVisibility(base, isVisible: true)
        #expect(VisibleLayerStack(doc).layers.count == 4)
    }
}
