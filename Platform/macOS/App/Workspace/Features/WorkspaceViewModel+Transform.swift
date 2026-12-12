import AppKit
import os

extension WorkspaceViewModel {
    var isApplyingTransformCommit: Bool {
        get { editingSessions.isApplyingTransformCommit }
        set { editingSessions.isApplyingTransformCommit = newValue }
    }

    var transformCommitRequestID: UUID? {
        get { editingSessions.transformCommitRequestID }
        set { editingSessions.transformCommitRequestID = newValue }
    }

    var freeTransformUsesImplicitSelection: Bool {
        get { editingSessions.freeTransformUsesImplicitSelection }
        set { editingSessions.freeTransformUsesImplicitSelection = newValue }
    }

    var activeMeshWarpDragControlPointIndices: Set<Int>? {
        get { editingSessions.activeMeshWarpDragControlPointIndices }
        set { editingSessions.activeMeshWarpDragControlPointIndices = newValue }
    }

    var transformState: TransformInteractionState {
        get { editingSessions.transformState }
        set { editingSessions.transformState = newValue }
    }

    var activeFreeTransformInteractionMode: FreeTransformInteractionMode? {
        get { editingSessions.activeFreeTransformInteractionMode }
        set { editingSessions.activeFreeTransformInteractionMode = newValue }
    }

    var isFreeTransformDragging: Bool {
        get { editingSessions.isFreeTransformDragging }
        set { editingSessions.isFreeTransformDragging = newValue }
    }

    var selectedMeshWarpControlPointIndices: Set<Int> {
        get { editingSessions.selectedMeshWarpControlPointIndices }
        set { editingSessions.selectedMeshWarpControlPointIndices = newValue }
    }

    var freeTransformPreview: FreeTransformPreview {
        get { editingSessions.freeTransformPreview }
        set { editingSessions.freeTransformPreview = newValue }
    }

    var isTransformingSelection: Bool {
        get { editingSessions.isTransformingSelection }
        set { editingSessions.isTransformingSelection = newValue }
    }

    func beginSelectionTransform(at start: CanvasPoint) {
        beginSelectionTransform(at: start, mode: .move)
    }

    func setFreeTransformToolMode(_ mode: FreeTransformToolMode) {
        guard !isApplyingTransformCommit else { return }
        guard workspace.toolSession.activeTool == .freeTransform else { return }
        guard !isApplyingTransformCommit, freeTransformToolMode != mode else { return }

        if mode == .standard,
           freeTransformMeshWarpGrid?.isIdentity == false {
            showStatus(.init(kind: .info, message: "请先应用或取消网格变形"))
            return
        }

        freeTransformToolMode = mode
        switch mode {
        case .standard:
            transformState.meshWarpGrid = nil
            transformState.dragStartMeshWarpGrid = nil
            setFreeTransformMeshWarpGrid(nil)
        case .mesh:
            ensureFreeTransformMeshWarpGridIfNeeded()
        }
        transformPreviewRevision &+= 1
        relayIdeationOperation(.setFreeTransformToolMode(mode))
    }

    func beginSelectionTransform(at start: CanvasPoint, mode: FreeTransformInteractionMode) {
        beginSelectionTransform(at: start, mode: mode, modifiers: [])
    }

    func beginSelectionTransform(
        at start: CanvasPoint,
        mode: FreeTransformInteractionMode,
        modifiers: NSEvent.ModifierFlags
    ) {
        ideationBranchActivityHandler?()
        guard !isApplyingTransformCommit else { return }
        ensureWholeLayerInteractionBoundsAvailableIfNeeded(for: bootstrap.workspaceStore.state)
        activateImplicitFreeTransformSelectionIfNeeded()
        guard effectiveTransformOperationShape != nil else { return }
        if freeTransformToolMode == .mesh {
            ensureFreeTransformMeshWarpGridIfNeeded()
            switch mode {
            case .meshPoint(let index):
                let wasSelected = selectedMeshWarpControlPointIndices.contains(index)
                let togglesSelection = modifiers.contains(.shift)
                selectedMeshWarpControlPointIndices = updatedMeshWarpControlPointSelection(
                    current: selectedMeshWarpControlPointIndices,
                    clickedIndex: index,
                    togglesSelection: togglesSelection
                )
                activeMeshWarpDragControlPointIndices = togglesSelection && wasSelected
                    ? []
                    : selectedMeshWarpControlPointIndices
            case .move:
                selectedMeshWarpControlPointIndices = []
                activeMeshWarpDragControlPointIndices = nil
            case .meshArea:
                selectedMeshWarpControlPointIndices = []
                activeMeshWarpDragControlPointIndices = nil
            case .scale, .rotate:
                activeMeshWarpDragControlPointIndices = nil
            }
        }

        if transformState.isActive {
            // 已经激活（freeTransform 工具多次拖动）：只开始新的拖动，不重置 accumulated offset
            transformState.beginDrag(at: start, mode: mode)
        } else {
            transformState.beginSession(at: start, mode: mode)
        }
        isFreeTransformDragging = true
        activeFreeTransformInteractionMode = mode
        freeTransformMoveLogCount = 0
        if mode == .move {
            transformLogger.debug("[transform] overlayHiddenDuringMove=true")
        }
        setFreeTransformPreview(transformState.preview)
        isTransformingSelection = transformState.isActive
        relayIdeationOperation(.beginSelectionTransform(
            start: start,
            mode: mode,
            modifiers: .init(flags: modifiers)
        ))
    }

    func updateSelectionTransform(to point: CanvasPoint) {
        updateSelectionTransform(to: point, modifiers: [])
    }

    func updateSelectionTransform(
        to point: CanvasPoint,
        modifiers: NSEvent.ModifierFlags
    ) {
        ideationBranchActivityHandler?()
        guard
            isTransformingSelection, !isApplyingTransformCommit,
            let dragStartPoint = transformState.dragStartPoint
        else {
            return
        }

        switch transformState.interactionMode {
        case .move:
            if freeTransformToolMode == .mesh,
               let startGrid = transformState.dragStartMeshWarpGrid {
                let delta = CanvasPoint(
                    x: point.x - dragStartPoint.x,
                    y: point.y - dragStartPoint.y
                )
                let nextGrid = startGrid.translated(by: delta)
                transformState.meshWarpGrid = nextGrid
                setFreeTransformMeshWarpGrid(nextGrid)
                break
            }
            let nextPreview = freeTransformTranslatedPreview(
                dragStartPoint: dragStartPoint,
                currentPoint: point,
                startPreview: transformState.dragStartPreview
            )
            transformState.preview = nextPreview
            transformState.accumulatedOffset = nextPreview.translation
            if freeTransformMoveLogCount < 10 {
                transformLogger.debug(
                    "[transform] moveTranslation x=\(nextPreview.translation.x, privacy: .public) y=\(nextPreview.translation.y, privacy: .public)"
                )
                freeTransformMoveLogCount += 1
            }
            setFreeTransformPreview(nextPreview)
        case .scale(let handle):
            guard let shape = effectiveTransformInteractionShape else { return }
            let uniformScaleEnabled = modifiers.contains(.command)
            let nextPreview = freeTransformScaledPreview(
                bounds: shape.bounds,
                handle: handle,
                dragStartPoint: dragStartPoint,
                currentPoint: point,
                startPreview: transformState.dragStartPreview,
                uniformScale: uniformScaleEnabled
            )
            transformState.preview = nextPreview
            transformState.accumulatedOffset = nextPreview.translation
            transformLogger.debug(
                "[transform] uniformScaleEnabled=\(uniformScaleEnabled, privacy: .public) scaleX=\(nextPreview.scaleX, privacy: .public) scaleY=\(nextPreview.scaleY, privacy: .public)"
            )
            setFreeTransformPreview(nextPreview)
        case .rotate:
            guard let shape = effectiveTransformInteractionShape else { return }
            let nextPreview = rotatedPreview(
                for: shape.bounds,
                dragStartPoint: dragStartPoint,
                currentPoint: point,
                startPreview: transformState.dragStartPreview
            )
            transformState.preview = nextPreview
            transformState.accumulatedOffset = nextPreview.translation
            setFreeTransformPreview(nextPreview)
        case .meshPoint(let index):
            guard let startGrid = transformState.dragStartMeshWarpGrid else { return }
            let delta = CanvasPoint(
                x: point.x - dragStartPoint.x,
                y: point.y - dragStartPoint.y
            )
            let draggedIndices = activeMeshWarpDragControlPointIndices ?? [index]
            let nextGrid = startGrid.movingControlPoints(at: draggedIndices, by: delta)
            transformState.meshWarpGrid = nextGrid
            setFreeTransformMeshWarpGrid(nextGrid)
        case .meshArea(let parameter):
            guard let startGrid = transformState.dragStartMeshWarpGrid else { return }
            let delta = CanvasPoint(
                x: point.x - dragStartPoint.x,
                y: point.y - dragStartPoint.y
            )
            let nextGrid = startGrid.movingSurface(at: parameter, by: delta)
            transformState.meshWarpGrid = nextGrid
            setFreeTransformMeshWarpGrid(nextGrid)
        }
        relayIdeationOperation(.updateSelectionTransform(point: point))
    }

    /// Coordinator가 GPU offset을 직접 계산한 경우 사용 (선택 없는 전체 레이어 이동)
    func setTransformPreviewOffset(_ offset: CanvasPoint) {
        guard !isApplyingTransformCommit else { return }
        ideationBranchActivityHandler?()
        let nextPreview = FreeTransformPreview(
            translation: offset,
            scaleX: freeTransformPreview.scaleX,
            scaleY: freeTransformPreview.scaleY,
            rotationRadians: freeTransformPreview.rotationRadians
        )
        transformState.preview = nextPreview
        transformState.accumulatedOffset = nextPreview.translation
        setFreeTransformPreview(nextPreview)
        relayIdeationOperation(.setTransformPreviewOffset(offset))
    }

    func commitSelectionTransform(at end: CanvasPoint) {
        commitSelectionTransform(at: end, modifiers: [])
    }

    func commitSelectionTransform(
        at end: CanvasPoint,
        modifiers: NSEvent.ModifierFlags
    ) {
        ideationBranchActivityHandler?()
        _ = modifiers
        guard
            isTransformingSelection, !isApplyingTransformCommit,
            transformState.dragStartPoint != nil
        else {
            return
        }

        if workspace.toolSession.activeTool == .freeTransform {
            transformState.endInteraction()
            activeMeshWarpDragControlPointIndices = nil
            isFreeTransformDragging = false
            activeFreeTransformInteractionMode = nil
            transformLogger.debug("[transform] overlayHiddenDuringMove=false")
            setFreeTransformPreview(transformState.preview)
        } else {
            let delta = transformState.finishDrag(at: end)
            transformPreviewOffset = transformState.accumulatedOffset
            guard delta.x != 0 || delta.y != 0 else {
                cancelSelectionTransform(clearSelectionAfterCancel: freeTransformUsesImplicitSelection)
                return
            }
            applySelectionTransform(clearSelectionAfterApply: freeTransformUsesImplicitSelection)
        }
        relayIdeationOperation(.commitSelectionTransform(end: end))
    }

    func deferSwitchUntilTransformApplies(_ destination: TransformSwitchDestination) -> Bool {
        guard transformState.isActive, transformState.hasPendingTransform else { return false }
        transformState.destinationAfterApply = destination
        if !isApplyingTransformCommit { applySelectionTransform(clearSelectionAfterApply: true) }
        return true
    }

    private func rejectTransformCommit() {
        transformCommitRequestID = nil
        isApplyingTransformCommit = false
        transformState.destinationAfterApply = nil
    }

    func applySelectionTransform() {
        ideationBranchActivityHandler?()
        applySelectionTransform(clearSelectionAfterApply: true)
        relayIdeationOperation(.applySelectionTransform)
    }

    func applySelectionTransform(clearSelectionAfterApply: Bool) {
        guard !isApplyingTransformCommit else { return }
        guard let pendingSelection = rasterJobs.pending else {
            applyPreparedSelectionTransform(clearSelectionAfterApply: clearSelectionAfterApply)
            return
        }
        // A geometric preview can still be acquiring its exact antialiased mask.
        // Wait for that accepted selection, including pending boolean combinations.
        let requestID = UUID()
        transformCommitRequestID = requestID
        isApplyingTransformCommit = true
        let version = documentSession.version
        let epoch = rasterJobs.revision
        let target = workspace.document.activeLayerID
        let tool = workspace.toolSession.activeTool
        Task { [weak self] in
            await pendingSelection.value
            guard let self, self.transformCommitRequestID == requestID else { return }
            self.isApplyingTransformCommit = false
            self.transformCommitRequestID = nil
            guard self.documentSession.version == version, self.rasterJobs.revision == epoch,
                  self.workspace.document.activeLayerID == target, self.workspace.toolSession.activeTool == tool else {
                self.rejectTransformCommit()
                self.showStatus(.init(kind: .info, message: "选区或画布已变化，已取消本次变形"))
                return
            }
            self.applyPreparedSelectionTransform(clearSelectionAfterApply: clearSelectionAfterApply)
        }
    }

    private func applyPreparedSelectionTransform(clearSelectionAfterApply: Bool) {
        guard
            isTransformingSelection,
            let selectionShape = effectiveTransformOperationShape
        else {
            showStatus(.init(kind: .info, message: "当前没有活动变形"))
            return
        }

        guard !isApplyingTransformCommit else { return }

        let isFreeTransform = workspace.toolSession.activeTool == .freeTransform
        let preview = isFreeTransform ? freeTransformPreview : transformState.preview
        let meshWarpGrid = isFreeTransform && freeTransformToolMode == .mesh
            ? freeTransformMeshWarpGrid
            : nil
        let pixelDeltaX = Int(preview.translation.x.rounded())
        let pixelDeltaY = Int(preview.translation.y.rounded())
        let shouldClearSelection = clearSelectionAfterApply || freeTransformUsesImplicitSelection
        let capturedFreeTransformUsesImplicit = freeTransformUsesImplicitSelection
        let canvasSize = workspace.document.canvasSize
        let applyStart = DispatchTime.now().uptimeNanoseconds

        guard !preview.isIdentity || meshWarpGrid?.isIdentity == false else {
            transformState.reset()
            setFreeTransformMeshWarpGrid(nil)
            isFreeTransformDragging = false
            activeFreeTransformInteractionMode = nil
            freeTransformMoveLogCount = 0
            transformLogger.debug("[transform] overlayHiddenDuringMove=false")
            setFreeTransformPreview(.identity)
            isTransformingSelection = false
            freeTransformUsesImplicitSelection = false
            implicitFreeTransformSelectionShape = nil
            refresh()
            showStatus(.init(kind: .info, message: "没有变形"))
            return
        }

        guard let layerID = bootstrap.interactionController.activeEditableLayerID() else {
            transformState.reset()
            setFreeTransformMeshWarpGrid(nil)
            isFreeTransformDragging = false
            activeFreeTransformInteractionMode = nil
            freeTransformMoveLogCount = 0
            transformLogger.debug("[transform] overlayHiddenDuringMove=false")
            setFreeTransformPreview(.identity)
            isTransformingSelection = false
            freeTransformUsesImplicitSelection = false
            implicitFreeTransformSelectionShape = nil
            showStatus(.init(kind: .info, message: "当前图层已锁定"))
            refresh()
            return
        }

        guard
            let surfaceID = bootstrap.layerSurfaceStore.surfaceID(for: layerID),
            let texture = bootstrap.layerSurfaceStore.readTexture(for: surfaceID)
        else {
            transformState.reset()
            setFreeTransformMeshWarpGrid(nil)
            isFreeTransformDragging = false
            activeFreeTransformInteractionMode = nil
            freeTransformMoveLogCount = 0
            setFreeTransformPreview(.identity)
            isTransformingSelection = false
            freeTransformUsesImplicitSelection = false
            implicitFreeTransformSelectionShape = nil
            showStatus(.init(kind: .error, message: "无法访问当前图层"))
            refresh()
            return
        }

        let requestID = UUID()
        transformCommitRequestID = requestID
        let capturedVersion = documentSession.version
        let capturedSelectionRevision = selectionRevision
        let sourceCursor = bootstrap.layerSurfaceStore.changeJournal(for: .init(layerID: layerID, kind: .content)).cursor
        isApplyingTransformCommit = true
        let capturedPreview = preview
        let capturedMeshWarpGrid = meshWarpGrid
        let buildStart = DispatchTime.now().uptimeNanoseconds

        transformPreviewSessionBuilder.makeSession(
            activeLayerSurfaceID: surfaceID,
            sourceTexture: texture,
            canvasSize: canvasSize,
            selectionShape: selectionShape,
            interactionBounds: effectiveTransformInteractionShape?.bounds,
            selectionRevision: selectionRevision,
            canvasContentRevision: canvasContentRevision,
            metal: bootstrap.metalContext
        ) { [weak self] session in
            guard let self, self.transformCommitRequestID == requestID else { return }

            let buildDurationMs = Double(DispatchTime.now().uptimeNanoseconds - buildStart) / 1_000_000
            self.transformLogger.debug(
                "[apply] sessionBuildMs=\(buildDurationMs, privacy: .public) success=\(session != nil, privacy: .public)"
            )

            guard let session else {
                self.rejectTransformCommit()
                self.refresh()
                self.showStatus(.init(kind: .error, message: "无法准备变形预览"))
                return
            }

            let compositor: TransformGPUCompositor
            do {
                compositor = try self.transformGPUCompositorResult.get()
            } catch {
                self.rejectTransformCommit()
                self.refresh()
                self.showStatus(.init(kind: .error, message: error.localizedDescription))
                return
            }

            let composeStart = DispatchTime.now().uptimeNanoseconds
            compositor.composeTransformedTexture(
                session: session,
                preview: capturedPreview,
                meshWarpGrid: capturedMeshWarpGrid,
                canvasSize: canvasSize,
                metal: self.bootstrap.metalContext
            ) { [weak self] targetTexture in
                guard let self, self.transformCommitRequestID == requestID else { return }

                let composeDurationMs = Double(DispatchTime.now().uptimeNanoseconds - composeStart) / 1_000_000
                self.transformLogger.debug(
                    "[apply] gpuComposeMs=\(composeDurationMs, privacy: .public) success=\(targetTexture != nil, privacy: .public)"
                )

                guard let targetTexture else {
                    self.rejectTransformCommit()
                    self.refresh()
                    self.showStatus(.init(kind: .error, message: "GPU 合成失败"))
                    return
                }

                guard
                    self.documentSession.version == capturedVersion,
                    self.selectionRevision == capturedSelectionRevision,
                    self.bootstrap.layerSurfaceStore.readTexture(for: surfaceID) === texture,
                    self.bootstrap.layerSurfaceStore.changeJournal(for: .init(layerID: layerID, kind: .content)).cursor == sourceCursor,
                    self.bootstrap.interactionController.activeEditableLayerID() == layerID,
                    self.bootstrap.layerSurfaceStore.surfaceID(for: layerID) == surfaceID
                else {
                    self.rejectTransformCommit()
                    self.refresh()
                    self.showStatus(.init(kind: .info, message: "目标图层已变化，已取消本次变形"))
                    return
                }

#if DEBUG
                guard !self.debugRejectsPixelEditCompletion else {
                    self.rejectTransformCommit()
                    return
                }
#endif
                guard self.checkpointHistoryIfPossible(operationKind: "transform.apply",
                    candidateChangedLayerIDs: [layerID], captureMode: .inPlaceChangedLayers([layerID])) else {
                    self.rejectTransformCommit()
                    return
                }
                self.transformCommitRequestID = nil
                self.bootstrap.layerSurfaceStore.swapTexture(for: surfaceID, with: targetTexture)

                let destination = self.transformState.destinationAfterApply
                self.isApplyingTransformCommit = false
                self.transformState.reset()
                self.setFreeTransformMeshWarpGrid(nil)
                self.isFreeTransformDragging = false
                self.activeFreeTransformInteractionMode = nil
                self.freeTransformMoveLogCount = 0
                self.transformLogger.debug("[transform] overlayHiddenDuringMove=false")
                self.setFreeTransformPreview(.identity)
                self.isTransformingSelection = false
                self.freeTransformUsesImplicitSelection = false
                self.implicitFreeTransformSelectionShape = nil

                self.bootstrap.workspaceStore.updateSelection { selection in
                    if shouldClearSelection {
                        selection.committedShape = nil
                    } else if !capturedFreeTransformUsesImplicit,
                              abs(capturedPreview.scaleX - 1) < 0.0001,
                              abs(capturedPreview.scaleY - 1) < 0.0001,
                              abs(capturedPreview.rotationRadians) < 0.0001 {
                        selection.committedShape = selection.committedShape?
                            .translatedBy(x: Double(pixelDeltaX), y: Double(pixelDeltaY))
                            .clamped(to: canvasSize)
                    }
                    selection.inProgressShape = nil
                    selection.anchorPoint = nil
                    selection.activeKind = nil
                }

                self.noteCanvasContentChanged(changedLayerIDs: [layerID])
                self.refresh(invalidatedLayerIDs: [layerID])

                let totalDurationMs = Double(DispatchTime.now().uptimeNanoseconds - applyStart) / 1_000_000
                self.transformLogger.debug("[apply] totalMs=\(totalDurationMs, privacy: .public)")
                self.showStatus(.init(
                    kind: .success,
                    message: capturedMeshWarpGrid != nil ? "已应用网格变形" : (
                        abs(capturedPreview.scaleX - 1) < 0.0001 &&
                        abs(capturedPreview.scaleY - 1) < 0.0001 &&
                        abs(capturedPreview.rotationRadians) < 0.0001
                    ) ? "已移动" : "已应用变形"
                ))
                switch destination {
                case .layer(let id): self.selectLayer(id)
                case .tool(let tool): self.selectTool(tool)
                case nil: break
                }
            }
        }
    }
}
