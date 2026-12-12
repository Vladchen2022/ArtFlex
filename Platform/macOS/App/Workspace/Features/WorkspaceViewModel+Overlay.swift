import AppKit

extension WorkspaceViewModel {
    var curveAdjustmentSession: CurveAdjustmentSession? {
        get { editingSessions.curveAdjustmentSession }
        set { editingSessions.curveAdjustmentSession = newValue }
    }

    var colorAdjustmentSession: ColorAdjustmentSession? {
        get { editingSessions.colorAdjustmentSession }
        set { editingSessions.colorAdjustmentSession = newValue }
    }

    var transformPreviewOffset: CanvasPoint {
        get { editingSessions.transformPreviewOffset }
        set { editingSessions.transformPreviewOffset = newValue }
    }

    private var hidesSelectionOverlayForAdjustmentPreview: Bool {
        if let colorAdjustmentSession,
           colorAdjustmentSession.hasPendingCommittedEffect,
           case .selection = colorAdjustmentSession.source {
            return true
        }
        if let curveAdjustmentSession,
           curveAdjustmentSession.hasPendingCommittedEffect,
           case .selection = curveAdjustmentSession.source {
            return true
        }
        return false
    }

    // 选区变化时同步到 proxy（由 refreshLightweight 调用）
    func syncSelectionOverlayProxy() {
        let state = bootstrap.workspaceStore.state
        var sel = state.selection
        if let draft = selectionRefinementDraft {
            sel.committedShape = draft.preview
            sel.inProgressShape = nil
        }
        selectionOverlayProxy.isRefinementPreview = selectionRefinementDraft?.showsOverlay == true
        if selectionOverlayProxy.displayShape != sel.displayShape {
            selectionOverlayProxy.redrawRevision &+= 1
            selectionOverlayProxy.displayShape = sel.displayShape
        }
        if selectionOverlayProxy.committedShape != sel.committedShape {
            selectionOverlayProxy.committedShapeRevision &+= 1
            selectionOverlayProxy.committedShape = sel.committedShape
        }
        if selectionOverlayProxy.inProgressShape != sel.inProgressShape {
            selectionOverlayProxy.inProgressShape = sel.inProgressShape
        }
        if selectionOverlayProxy.isHiddenForTransientAdjustment != hidesSelectionOverlayForAdjustmentPreview {
            selectionOverlayProxy.isHiddenForTransientAdjustment = hidesSelectionOverlayForAdjustmentPreview
        }
        if selectionOverlayProxy.activeCombineMode != sel.activeCombineMode {
            selectionOverlayProxy.activeCombineMode = sel.activeCombineMode
        }
        if selectionOverlayProxy.isApplyingTransformCommit != isApplyingTransformCommit {
            selectionOverlayProxy.isApplyingTransformCommit = isApplyingTransformCommit
        }
        if selectionOverlayProxy.isTransformingSelection != isTransformingSelection {
            selectionOverlayProxy.isTransformingSelection = isTransformingSelection
        }
        if selectionOverlayProxy.activeTool != state.toolSession.activeTool {
            selectionOverlayProxy.activeTool = state.toolSession.activeTool
        }
        if selectionOverlayProxy.smartSelectionDisplayMode != smartSelectionDisplayMode {
            selectionOverlayProxy.smartSelectionDisplayMode = smartSelectionDisplayMode
        }
        if selectionOverlayProxy.transformPreviewOffset != transformPreviewOffset {
            selectionOverlayProxy.transformPreviewOffset = transformPreviewOffset
        }
        if selectionOverlayProxy.selectionMovePreviewOffset != selectionMovePreviewOffset {
            selectionOverlayProxy.selectionMovePreviewOffset = selectionMovePreviewOffset
        }
        if selectionOverlayProxy.hidesImplicitFreeTransformSelectionOverlay != hidesImplicitFreeTransformSelectionOverlay {
            selectionOverlayProxy.hidesImplicitFreeTransformSelectionOverlay = hidesImplicitFreeTransformSelectionOverlay
        }
        if selectionOverlayProxy.isFreeTransformDragging != isFreeTransformDragging {
            selectionOverlayProxy.isFreeTransformDragging = isFreeTransformDragging
        }
        if selectionOverlayProxy.activeFreeTransformInteractionMode != activeFreeTransformInteractionMode {
            selectionOverlayProxy.activeFreeTransformInteractionMode = activeFreeTransformInteractionMode
        }
    }

    func syncNavigatorPreviewProxy() {
        let snapshot = navigatorSceneSnapshot
        guard navigatorPreviewProxy.sceneSnapshot != snapshot else { return }
        navigatorPreviewProxy.sceneSnapshot = snapshot
    }
}
