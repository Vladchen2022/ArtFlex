import ArtFlexPolicies
import ArtFlexLifecycle
import AppKit

extension WorkspaceViewModel {
    func documentScopedFileSelection<Value>(
        _ action: @escaping (WorkspaceViewModel, Value?) -> Void
    ) -> (Value?) -> Void {
        let generation = documentRenderGeneration
        return { [weak self] value in
            guard let self, self.documentRenderGeneration == generation else { return }
            action(self, value)
        }
    }

    var metalContext: MetalDeviceContext {
        bootstrap.metalContext
    }

    var layerSurfaceStore: StageOneLayerSurfaceStore {
        bootstrap.layerSurfaceStore
    }

    var eyedropperSampler: EyedropperSampler {
        bootstrap.eyedropperSampler
    }

    @discardableResult
    func checkpointSingleLayerHistoryIfPossible(
        layerID: LayerID,
        operationKind: String,
        workspaceOverride: WorkspaceState? = nil
    ) -> Bool {
        checkpointHistoryIfPossible(
            operationKind: operationKind,
            candidateChangedLayerIDs: [layerID],
            captureMode: .inPlaceChangedLayers([layerID]),
            workspaceOverride: workspaceOverride
        )
    }

    func finalizeCommittedSingleLayerMutation(_ layerID: LayerID) {
        thumbnails.invalidate(layerID)
        bootstrap.strokeEngine.resetBrushPipelineState()
        clearRecentBrushAdjustmentState()
        noteCanvasContentChanged(changedLayerIDs: [layerID])
        refresh(invalidatedLayerIDs: [layerID])
        recordDrawingActivityIfNeeded()
    }

    func clearCommittedSelectionWithoutHistory() {
        rasterJobs.cancel()
        pendingCombineMode = nil
        pendingCombineBaseShape = nil
        editingSessions.lasso = LassoSamples()
        lassoSamplingDebugPoints = []
        samePathPreviewDebugShape = nil
        samePathCommittedDebugShape = nil
        bootstrap.workspaceStore.updateSelection { selection in
            selection = .empty
        }
    }

    func syncSelectionOverlayForAdjustmentState() {
        syncSelectionOverlayProxy()
    }

    func presentWorkspaceStatus(
        kind: WorkspaceStatus.Kind,
        message: String
    ) {
        showStatus(.init(kind: kind, message: message))
    }

    func setBrightnessAdjustmentEditorMode(_ mode: BrightnessAdjustmentEditorMode) {
        brightnessAdjustmentEditorMode = mode
        syncBrightnessAdjustmentHotkeyState()
    }

    static func normalizeDisabledToolsIfNeeded(in store: WorkspaceStore) {
        let activeTool = store.state.toolSession.activeTool
        let normalizedTool = normalizedAvailableTool(activeTool)
        guard normalizedTool != activeTool else { return }
        store.updateToolSession { session in
            session.activeTool = normalizedTool
        }
    }

    static func normalizedViewportRotation(_ angleDegrees: Double) -> Double {
        var normalized = angleDegrees.truncatingRemainder(dividingBy: 360)
        if normalized > 180 {
            normalized -= 360
        } else if normalized <= -180 {
            normalized += 360
        }
        return normalized
    }

    func currentSceneSnapshot(for state: WorkspaceState) -> CanvasSceneSnapshot {
        var snapshot = WorkspaceViewModel.makeSceneSnapshot(
            workspace: state,
            bootstrap: bootstrap,
            canvasContentRevision: canvasContentRevision,
            selectionRevision: selectionRevision,
            viewportRevision: viewportRevision
        )
        if state.toolSession.activeTool == .freeTransform {
            snapshot.selectionShape = effectiveTransformInteractionShape.map {
                SelectionShape(
                    kind: .rectangle,
                    bounds: $0.bounds,
                    pathPoints: []
                )
            }
        }
        return snapshot
    }

    @discardableResult
    func resolveTransformSession(reason: TransformResolutionReason) -> Bool {
        switch transformState.resolutionAction(for: reason) {
        case .none:
            return false
        case .applyAndClearSelection:
            applySelectionTransform(clearSelectionAfterApply: true)
        case .cancelAndClearSelection:
            cancelSelectionTransform(clearSelectionAfterCancel: true)
        case .cancelAndPreserveSelection:
            cancelSelectionTransform(clearSelectionAfterCancel: false)
        }

        return true
    }
}
