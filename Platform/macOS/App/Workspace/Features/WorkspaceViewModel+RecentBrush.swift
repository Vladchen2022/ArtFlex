import AppKit

struct RecentBrushAdjustmentSyncState: Equatable {
    let layerID: LayerID?
    let selectionLimit: Int
    let selectionCount: Int
    let opacity: Float
    let brightness: Float
    let saturation: Float
    let showsSelectionHighlight: Bool
}

extension WorkspaceViewModel {
    private func currentRecentBrushAdjustmentLayerID() -> LayerID? {
        guard workspace.toolSession.activeTool == .brush else {
            return nil
        }
        return bootstrap.interactionController.activeEditableLayerID()
    }

    func currentRecentBrushAdjustmentLimit() -> Int {
        guard let layerID = currentRecentBrushAdjustmentLayerID() else {
            return 0
        }
        return bootstrap.strokeEngine.recentAdjustableBrushCommitCount(for: layerID)
    }

    nonisolated static func resolvedRecentBrushAdjustmentSelectionCount(
        preferredCount: Int,
        limit: Int
    ) -> Int {
        guard limit > 0 else {
            return 0
        }
        return min(max(preferredCount, 1), limit)
    }

    func recentBrushAdjustmentValuesMatch(_ lhs: Float, _ rhs: Float) -> Bool {
        abs(lhs - rhs) < 0.0005
    }

    func shouldBakeRecentBrushAdjustmentBeforeStartingNewBrushStroke() -> Bool {
        guard workspace.toolSession.activeTool == .brush else {
            return false
        }
        guard recentBrushAdjustmentSelectedCount > 0 else {
            return false
        }
        guard quickColorPickerState == nil else {
            return false
        }
        return bootstrap.strokeEngine.hasPendingBrushCommitJobs
    }

    func syncRecentBrushAdjustmentState(showsSelectionHighlight: Bool? = nil) {
        let recentBrushSelectionLimit = currentRecentBrushAdjustmentLimit()
        recentBrushAdjustmentSelectedCount = Self.resolvedRecentBrushAdjustmentSelectionCount(
            preferredCount: recentBrushAdjustmentSelectedCount,
            limit: recentBrushSelectionLimit
        )
        recentBrushAdjustmentOpacity = min(max(recentBrushAdjustmentOpacity, 0), 1)
        recentBrushAdjustmentBrightness = min(max(recentBrushAdjustmentBrightness, -1), 1)
        recentBrushAdjustmentSaturation = min(max(recentBrushAdjustmentSaturation, -1), 1)
        if recentBrushSelectionLimit == 0 {
            recentBrushAdjustmentOpacity = 1
            recentBrushAdjustmentBrightness = 0
            recentBrushAdjustmentSaturation = 0
        }

        let resolvedShowsSelectionHighlight = showsSelectionHighlight ?? isRecentBrushSelectionHighlightActive
        let resolvedLayerID = currentRecentBrushAdjustmentLayerID()
        let hasActiveAdjustment = resolvedLayerID != nil && recentBrushAdjustmentSelectedCount > 0
        let targetSyncState = RecentBrushAdjustmentSyncState(
            layerID: hasActiveAdjustment ? resolvedLayerID : nil,
            selectionLimit: recentBrushSelectionLimit,
            selectionCount: recentBrushAdjustmentSelectedCount,
            opacity: recentBrushAdjustmentOpacity,
            brightness: recentBrushAdjustmentBrightness,
            saturation: recentBrushAdjustmentSaturation,
            showsSelectionHighlight: hasActiveAdjustment ? resolvedShowsSelectionHighlight : false
        )

        let didUpdateQuickColorPickerState: Bool
        if var state = quickColorPickerDraftState ?? quickColorPickerState {
            let updatedState = QuickColorPickerState(
                anchorPoint: state.anchorPoint,
                panel: state.panel,
                recentBrushSelectionCount: recentBrushAdjustmentSelectedCount,
                recentBrushSelectionLimit: recentBrushSelectionLimit,
                recentBrushOpacity: recentBrushAdjustmentOpacity,
                recentBrushBrightness: recentBrushAdjustmentBrightness,
                recentBrushSaturation: recentBrushAdjustmentSaturation
            )
            didUpdateQuickColorPickerState = updatedState != state
            if updatedState != state {
                state = updatedState
                quickColorPickerDraftState = state
                quickColorPickerState = state
            }
        } else {
            didUpdateQuickColorPickerState = false
        }

        guard lastRecentBrushAdjustmentSyncState != targetSyncState || didUpdateQuickColorPickerState else {
            return
        }

        if let layerID = resolvedLayerID,
           recentBrushAdjustmentSelectedCount > 0 {
            bootstrap.strokeEngine.setRecentBrushAdjustment(
                layerID: layerID,
                selectedRecentCount: recentBrushAdjustmentSelectedCount,
                opacity: recentBrushAdjustmentOpacity,
                brightness: recentBrushAdjustmentBrightness,
                saturation: recentBrushAdjustmentSaturation,
                showsSelectionHighlight: resolvedShowsSelectionHighlight
            )
        } else {
            bootstrap.strokeEngine.clearRecentBrushAdjustment()
        }

        lastRecentBrushAdjustmentSyncState = targetSyncState
        recentBrushAdjustmentRedrawRevision &+= 1
    }

    func clearRecentBrushAdjustmentState() {
        recentBrushAdjustmentSelectedCount = 0
        recentBrushAdjustmentOpacity = 1
        recentBrushAdjustmentBrightness = 0
        recentBrushAdjustmentSaturation = 0
        isRecentBrushSelectionHighlightActive = false
        bootstrap.strokeEngine.clearRecentBrushAdjustment()
        lastRecentBrushAdjustmentSyncState = RecentBrushAdjustmentSyncState(
            layerID: nil,
            selectionLimit: currentRecentBrushAdjustmentLimit(),
            selectionCount: 0,
            opacity: 1,
            brightness: 0,
            saturation: 0,
            showsSelectionHighlight: false
        )
        if var state = quickColorPickerDraftState ?? quickColorPickerState {
            state.recentBrushSelectionCount = 0
            state.recentBrushSelectionLimit = currentRecentBrushAdjustmentLimit()
            state.recentBrushOpacity = 1
            state.recentBrushBrightness = 0
            state.recentBrushSaturation = 0
            quickColorPickerDraftState = state
            quickColorPickerState = state
        }
        recentBrushAdjustmentRedrawRevision &+= 1
    }
}
