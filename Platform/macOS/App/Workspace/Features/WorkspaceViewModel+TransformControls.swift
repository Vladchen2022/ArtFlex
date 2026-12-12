import AppKit
import os
@preconcurrency import Metal

extension WorkspaceViewModel {
    var implicitFreeTransformSelectionShape: SelectionShape? {
        get { editingSessions.implicitFreeTransformSelectionShape }
        set { editingSessions.implicitFreeTransformSelectionShape = newValue }
    }

    private(set) var freeTransformMeshWarpGrid: MeshWarpGrid? {
        get { editingSessions.freeTransformMeshWarpGrid }
        set { editingSessions.freeTransformMeshWarpGrid = newValue }
    }

    func cancelSelectionTransform() {
        ideationBranchActivityHandler?()
        cancelSelectionTransform(clearSelectionAfterCancel: false)
        relayIdeationOperation(.cancelSelectionTransform)
    }

    func cancelSelectionTransform(clearSelectionAfterCancel: Bool) {
        transformCommitRequestID = nil
        isApplyingTransformCommit = false
        transformState.reset()
        setFreeTransformMeshWarpGrid(nil)
        isFreeTransformDragging = false
        activeFreeTransformInteractionMode = nil
        freeTransformMoveLogCount = 0
        transformLogger.debug("[transform] overlayHiddenDuringMove=false")
        setFreeTransformPreview(.identity)
        isTransformingSelection = transformState.isActive
        let shouldClearSelection = clearSelectionAfterCancel || freeTransformUsesImplicitSelection

        if shouldClearSelection {
            bootstrap.workspaceStore.updateSelection { selection in
                selection = .empty
            }
        }
        freeTransformUsesImplicitSelection = false
        implicitFreeTransformSelectionShape = nil

        refresh()
        showStatus(.init(kind: .info, message: "已取消变形"))
    }

    func setFreeTransformPreview(_ preview: FreeTransformPreview) {
        freeTransformPreview = preview
        transformPreviewOffset = preview.translation
        transformPreviewRevision &+= 1
    }

    var preciseFreeTransformInput: PreciseAffineInput? {
        guard workspace.toolSession.activeTool == .freeTransform,
              freeTransformToolMode == .standard,
              isTransformingSelection,
              let bounds = effectiveTransformInteractionShape?.bounds else {
            return nil
        }
        return PreciseAffineInput(
            bounds: bounds,
            preview: freeTransformPreview,
            locksAspectRatio: preciseTransformLocksAspectRatio
        )
    }

    func setPreciseFreeTransformInput(_ input: PreciseAffineInput) {
        guard !isApplyingTransformCommit else { return }
        guard workspace.toolSession.activeTool == .freeTransform,
              freeTransformToolMode == .standard,
              isTransformingSelection,
              let bounds = effectiveTransformInteractionShape?.bounds,
              let preview = input.resolvedPreview(bounds: bounds) else {
            showStatus(.init(kind: .info, message: "当前无法应用数值变形"))
            return
        }
        preciseTransformLocksAspectRatio = input.locksAspectRatio
        transformState.preview = preview
        transformState.accumulatedOffset = preview.translation
        setFreeTransformPreview(preview)
        showStatus(.init(kind: .info, message: "已更新数值变形预览"))
    }

    func flipFreeTransformHorizontally() {
        guard var input = preciseFreeTransformInput else {
            showStatus(.init(kind: .info, message: "当前无法水平翻转"))
            return
        }
        input.flipHorizontally()
        setPreciseFreeTransformInput(input)
        showStatus(.init(kind: .info, message: "已水平翻转变形预览"))
    }

    func flipFreeTransformVertically() {
        guard var input = preciseFreeTransformInput else {
            showStatus(.init(kind: .info, message: "当前无法垂直翻转"))
            return
        }
        input.flipVertically()
        setPreciseFreeTransformInput(input)
        showStatus(.init(kind: .info, message: "已垂直翻转变形预览"))
    }

    func setFreeTransformMeshWarpGrid(_ grid: MeshWarpGrid?) {
        freeTransformMeshWarpGrid = grid
        if grid == nil {
            selectedMeshWarpControlPointIndices = []
            activeMeshWarpDragControlPointIndices = nil
        }
        transformPreviewRevision &+= 1
    }

    func ensureFreeTransformMeshWarpGridIfNeeded() {
        guard freeTransformToolMode == .mesh else { return }
        guard freeTransformMeshWarpGrid == nil else { return }
        guard let bounds = effectiveTransformInteractionShape?.bounds else { return }

        var grid = MeshWarpGrid.regular(bounds: bounds)
        if !freeTransformPreview.isIdentity {
            grid = grid.applying(
                freeTransformAffineTransform(
                    bounds: bounds,
                    preview: freeTransformPreview
                )
            )
            transformState.preview = .identity
            transformState.accumulatedOffset = .init(x: 0, y: 0)
            setFreeTransformPreview(.identity)
        }
        transformState.meshWarpGrid = grid
        transformState.dragStartMeshWarpGrid = grid
        setFreeTransformMeshWarpGrid(grid)
    }

    func rotatedPreview(
        for bounds: CanvasRect,
        dragStartPoint: CanvasPoint,
        currentPoint: CanvasPoint,
        startPreview: FreeTransformPreview
    ) -> FreeTransformPreview {
        let center = CanvasPoint(
            x: bounds.origin.x + (bounds.size.x / 2) + startPreview.translation.x,
            y: bounds.origin.y + (bounds.size.y / 2) + startPreview.translation.y
        )
        let startAngle = atan2(dragStartPoint.y - center.y, dragStartPoint.x - center.x)
        let currentAngle = atan2(currentPoint.y - center.y, currentPoint.x - center.x)

        return FreeTransformPreview(
            translation: startPreview.translation,
            scaleX: startPreview.scaleX,
            scaleY: startPreview.scaleY,
            rotationRadians: startPreview.rotationRadians + (currentAngle - startAngle)
        )
    }

    func activateImplicitFreeTransformSelectionIfNeeded() {
        let currentState = bootstrap.workspaceStore.state
        guard currentState.toolSession.activeTool == .freeTransform else { return }
        guard currentState.selection.committedShape == nil else {
            freeTransformUsesImplicitSelection = false
            implicitFreeTransformSelectionShape = nil
            return
        }
        if implicitFreeTransformSelectionShape != nil {
            freeTransformUsesImplicitSelection = true
            return
        }
        guard let implicitSelection = implicitFreeTransformSelectionShape(from: currentState) else {
            freeTransformUsesImplicitSelection = false
            implicitFreeTransformSelectionShape = nil
            return
        }
        implicitFreeTransformSelectionShape = implicitSelection
        freeTransformUsesImplicitSelection = true
    }

    func primeWholeLayerFreeTransformIdleStateIfNeeded(for state: WorkspaceState) {
        guard state.toolSession.activeTool == .freeTransform else { return }
        ensureWholeLayerInteractionBoundsAvailableIfNeeded(for: state)
        activateImplicitFreeTransformSelectionIfNeeded()
        guard effectiveTransformOperationShape != nil else {
            isTransformingSelection = transformState.isActive
            return
        }
        if !transformState.isActive {
            transformState.beginSession(at: .init(x: 0, y: 0))
            transformState.dragStartPoint = nil // 只激活，不开始拖动
            setFreeTransformPreview(.identity)
        }
        if freeTransformToolMode == .mesh {
            ensureFreeTransformMeshWarpGridIfNeeded()
        }
        isTransformingSelection = transformState.isActive
    }

    var hidesImplicitFreeTransformSelectionOverlay: Bool {
        bootstrap.workspaceStore.state.toolSession.activeTool == .freeTransform && freeTransformUsesImplicitSelection
    }

    var effectiveTransformOperationShape: SelectionShape? {
        workspace.selection.committedShape ?? implicitFreeTransformSelectionShape
    }

    var effectiveTransformInteractionShape: SelectionShape? {
        if let committed = workspace.selection.committedShape {
            return committed
        }
        guard workspace.toolSession.activeTool == .freeTransform else {
            return nil
        }
        guard let bounds = currentWholeLayerInteractionBounds(for: workspace) else {
            return nil
        }
        return SelectionShape(
            kind: .rectangle,
            bounds: bounds,
            pathPoints: []
        )
    }

    var displayedMeshWarpGrid: MeshWarpGrid? {
        guard freeTransformToolMode == .mesh else { return nil }
        if let freeTransformMeshWarpGrid {
            return freeTransformMeshWarpGrid
        }
        guard let bounds = effectiveTransformInteractionShape?.bounds else { return nil }
        return MeshWarpGrid.regular(bounds: bounds)
    }

    var transformPreparationSelectionShape: SelectionShape? {
        if let committed = workspace.selection.committedShape {
            return committed
        }
        guard workspace.toolSession.activeTool == .freeTransform else {
            return nil
        }
        return implicitFreeTransformSelectionShape(from: workspace)
    }

    func implicitFreeTransformSelectionShape(from state: WorkspaceState) -> SelectionShape? {
        guard
            bootstrap.interactionController.activeEditableLayerID() != nil
        else {
            return nil
        }
        return SelectionShape(
            kind: .rectangle,
            bounds: CanvasRect(
                origin: .init(x: 0, y: 0),
                size: .init(
                    x: Double(state.document.canvasSize.width),
                    y: Double(state.document.canvasSize.height)
                )
            ),
            pathPoints: []
        )
    }

    private func wholeLayerInteractionBoundsKey(for state: WorkspaceState) -> LayerInteractionBoundsCache.Key? {
        guard state.toolSession.activeTool == .freeTransform else { return nil }
        guard state.selection.committedShape == nil else { return nil }
        guard
            let activeLayerID = bootstrap.interactionController.activeEditableLayerID(),
            let surfaceID = bootstrap.layerSurfaceStore.surfaceID(for: activeLayerID)
        else {
            return nil
        }
        return LayerInteractionBoundsCache.Key(
            surfaceID: surfaceID,
            canvasContentRevision: canvasContentRevision
        )
    }

    private func currentWholeLayerInteractionBounds(for state: WorkspaceState) -> CanvasRect? {
        wholeLayerInteractionBoundsKey(for: state).flatMap { interactionBounds.result(for: $0)?.rect }
    }

    private func boundsScan(for key: LayerInteractionBoundsCache.Key) -> (@Sendable () throws -> LayerContentBoundsResult)? {
        guard let texture = layerSurfaceStore.readTexture(for: key.surfaceID) else { return nil }
        let detector = bootstrap.layerContentBoundsDetector
        let queue = bootstrap.metalContext.commandQueue
        return { try detector.detect(texture: texture, commandQueue: queue) }
    }

    func resolveLayerBounds(_ key: LayerInteractionBoundsCache.Key) -> LayerContentBoundsResult? {
        if let known = interactionBounds.result(for: key) { return known }
        guard let scan = boundsScan(for: key) else { return nil }
        return interactionBounds.resolve(key, scan: scan)
    }

    func scheduleWholeLayerInteractionBoundsRefreshIfNeeded(for state: WorkspaceState) {
        guard let key = wholeLayerInteractionBoundsKey(for: state) else {
            interactionBounds.cancel()
            logWholeLayerOverlayUsesInteractionBounds(false)
            return
        }
        if let known = interactionBounds.result(for: key) {
            logWholeLayerOverlayUsesInteractionBounds(known.rect != nil)
            return
        }
        guard let scan = boundsScan(for: key) else { return }
        interactionBounds.schedule(key, scan: scan, isCurrent: { [weak self] in
            guard let self else { return false }
            return self.wholeLayerInteractionBoundsKey(for: self.workspace) == key
        }, completed: { [weak self] result in
            guard let self else { return }
            self.logWholeLayerOverlayUsesInteractionBounds(result.rect != nil)
            self.refreshSceneForInteractionBounds()
            self.syncSelectionOverlayProxy()
        })
    }

    func ensureWholeLayerInteractionBoundsAvailableIfNeeded(for state: WorkspaceState) {
        guard let key = wholeLayerInteractionBoundsKey(for: state), let result = resolveLayerBounds(key) else { return }
        logWholeLayerOverlayUsesInteractionBounds(result.rect != nil)
    }

    private func logWholeLayerOverlayUsesInteractionBounds(_ usesInteractionBounds: Bool) {
        guard workspace.toolSession.activeTool == .freeTransform else { return }
        guard workspace.selection.committedShape == nil else { return }
        guard lastLoggedWholeLayerOverlayUsesInteractionBounds != usesInteractionBounds else { return }
        lastLoggedWholeLayerOverlayUsesInteractionBounds = usesInteractionBounds
        transformLogger.debug(
            "[transform] wholeLayerUsesInteractionBoundsForOverlay=\(usesInteractionBounds, privacy: .public)"
        )
    }
}
