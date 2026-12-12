import AppKit

extension WorkspaceViewModel {
    func resolvedToolSessionForCanvasStrokes() -> ToolSessionState {
        return bootstrap.workspaceStore.state.toolSession
    }

    var colorAdjustmentRenderer: ColorAdjustmentRenderer {
        bootstrap.colorAdjustmentRenderer
    }

    var curveAdjustmentRenderer: CurveAdjustmentRenderer {
        bootstrap.curveAdjustmentRenderer
    }

    var colorAdjustmentStrokeEngine: MetalStrokeEngine {
        bootstrap.strokeEngine
    }

    func activeEditableAdjustmentLayerContext() -> PreparedAdjustmentLayerContext? {
        guard
            let layerID = bootstrap.interactionController.activeEditableLayerID(),
            let surfaceID = layerSurfaceStore.surfaceID(for: layerID),
            let texture = layerSurfaceStore.readTexture(for: surfaceID)
        else {
            return nil
        }

        return PreparedAdjustmentLayerContext(
            layerID: layerID,
            sourceTexture: texture
        )
    }

    func preparedEditableAdjustmentLayerContext(reason: String) -> PreparedAdjustmentLayerContext? {
        guard flushBrushEditingBoundary(reason: reason) else { return nil }
        return activeEditableAdjustmentLayerContext()
    }

    func activeEditableLayerIDForColorAdjustment() -> LayerID? {
        activeEditableAdjustmentLayerContext()?.layerID
    }

    func activeEditableLayerIDForCurveAdjustment() -> LayerID? {
        activeEditableLayerIDForColorAdjustment()
    }

    func selectionMaskBytesForColorAdjustment(
        shape: SelectionShape?,
        canvasSize: CanvasSize
    ) -> [UInt8] {
        SelectionMaskRasterizer.selectionMaskBytes(for: shape, canvasSize: canvasSize)
    }

    func selectionMaskBytesForCurveAdjustment(
        shape: SelectionShape?,
        canvasSize: CanvasSize
    ) -> [UInt8] {
        SelectionMaskRasterizer.selectionMaskBytes(for: shape, canvasSize: canvasSize)
    }

    func activeEditableLayerEffectBoundsForColorAdjustment() -> CanvasRect? {
        guard let layerID = activeEditableLayerIDForColorAdjustment(),
              let surfaceID = layerSurfaceStore.surfaceID(for: layerID) else {
            return nil
        }

        let key = LayerInteractionBoundsCache.Key(
            surfaceID: surfaceID,
            canvasContentRevision: canvasContentRevision
        )
        return resolveLayerBounds(key)?.rect
    }

    func activeEditableLayerEffectBoundsForCurveAdjustment() -> CanvasRect? {
        activeEditableLayerEffectBoundsForColorAdjustment()
    }

    func discardPendingBrushTipDraft() {
        brushTipDraft = BrushTipDraft()
    }
}
