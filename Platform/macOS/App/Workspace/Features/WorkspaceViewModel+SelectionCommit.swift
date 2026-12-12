import AppKit
import os
@preconcurrency import Metal

extension WorkspaceViewModel {

    func commitSelection(at end: CanvasPoint, modifiers: NSEvent.ModifierFlags = []) {
        guard !isWorkflowAdjustmentActive else { return }
        ideationBranchActivityHandler?()
        let storeSelection = bootstrap.workspaceStore.state.selection
        let currentStart = storeSelection.anchorPoint ?? end
        let currentKind = storeSelection.activeKind ?? .rectangle
        let previousCommittedShape = storeSelection.committedShape
        let canvasSize = workspace.document.canvasSize
        if workspace.toolSession.activeTool == .textureFill {
            let didCommit = commitTextureFillGesture(at: end, modifiers: modifiers)
            if didCommit {
                relayIdeationOperation(.commitSelection(end: end, modifiers: .init(flags: modifiers)))
            }
            return
        }
        if currentKind == .lasso {
            let lastRaw = activeLassoRawPoints.last ?? end
            let firstRaw = activeLassoRawPoints.first ?? end
            let rawBounds = activeLassoBounds ?? CanvasRect.bounding(points: activeLassoRawPoints)
            let message = "[commitSelection:begin] kind=lasso end=(\(end.x),\(end.y)) rawPointCount=\(self.activeLassoRawPoints.count) firstRaw=(\(firstRaw.x),\(firstRaw.y)) lastRaw=(\(lastRaw.x),\(lastRaw.y)) rawBoundsOrigin=(\(rawBounds.origin.x),\(rawBounds.origin.y)) rawBoundsSize=(\(rawBounds.size.x),\(rawBounds.size.y))"
            selectionTraceLogger.debug("\(message, privacy: .public)")
            appendSelectionTrace(message)
        }
        if Self.runSamePathCommitTest,
           currentKind == .lasso,
           workspace.selection.activeCombineMode == .replace,
           let previewShape = workspace.selection.inProgressShape,
           previewShape.kind == .lasso,
           previewShape.pathPoints.count >= 3 {
            let committedShape = SelectionShape(
                kind: .lasso,
                bounds: previewShape.bounds,
                pathPoints: previewShape.pathPoints
            )
            let message = "[samePathCommitTest] committedDirectly pointCount=\(committedShape.pathPoints.count) boundsOrigin=(\(committedShape.bounds.origin.x),\(committedShape.bounds.origin.y)) boundsSize=(\(committedShape.bounds.size.x),\(committedShape.bounds.size.y))"
            selectionTraceLogger.debug("\(message, privacy: .public)")
            appendSelectionTrace(message)
            bootstrap.workspaceStore.updateSelection { selection in
                selection.committedShape = committedShape
                selection.inProgressShape = nil
                selection.anchorPoint = nil
                selection.activeKind = nil
                selection.activeCombineMode = .replace
            }
            samePathPreviewDebugShape = previewShape
            samePathCommittedDebugShape = committedShape
            activeLassoRawPoints = []
            activeLassoPreviewPoints = []
            activeLassoBounds = nil
            refresh()
            return
        }
        let combineMode: SelectionCombineMode
        if let savedMode = pendingCombineMode {
            combineMode = savedMode
            pendingCombineMode = nil
        } else {
            combineMode = storeSelection.activeCombineMode
        }
        let input = SelectionGestureGeometry.selectionInput(
            kind: currentKind,
            currentStart: currentStart,
            end: end,
            activeLassoRawPoints: activeLassoRawPoints,
            inProgressShape: storeSelection.inProgressShape,
            modifiers: .init(flags: modifiers),
            combineMode: combineMode
        )
        guard !input.polygonShapes.isEmpty else {
            if combineMode == .replace, previousCommittedShape != nil,
               !checkpointSelectionChangeIfPossible(previousCommittedShape: previousCommittedShape) {
                discardSelectionGesturePreview()
                return
            }
            activeLassoRawPoints = []
            activeLassoPreviewPoints = []
            activeLassoBounds = nil
            bootstrap.workspaceStore.updateSelection { selection in
                if combineMode == .replace {
                    selection.committedShape = nil
                }
                selection.inProgressShape = nil
                selection.anchorPoint = nil
                selection.activeKind = nil
                selection.activeCombineMode = .replace
            }
            refresh()
            showStatus(.init(kind: .info, message: "选区太小"))
            return
        }
        if workspace.toolSession.activeTool == .lassoFill,
           let preferredShape = input.preferredDisplayShape {
            let operation: SelectionPixelOperation = combineMode == .subtract
                ? .clear
                : .fill(premultipliedPixel(from: workspace.toolSession.selectedColor))
            let successMessage = combineMode == .subtract ? "已删除套索区域像素" : "已填充套索区域"

            // Clear selection BEFORE creating the history checkpoint so undo
            // restores to a state without a leftover selection outline.
            activeLassoRawPoints = []
            activeLassoPreviewPoints = []
            activeLassoBounds = nil
            lassoSamplingDebugPoints = []
            samePathPreviewDebugShape = nil
            samePathCommittedDebugShape = nil
            bootstrap.workspaceStore.updateSelection { selection in
                selection.committedShape = nil
                selection.inProgressShape = nil
                selection.anchorPoint = nil
                selection.activeKind = nil
                selection.activeCombineMode = .replace
            }

            let didApplyPixelOperation: Bool
            if combineMode == .subtract {
                didApplyPixelOperation = applyPixelOperation(
                    to: preferredShape,
                    operation: operation,
                    historyOperationKind: "lasso.erase",
                    successMessage: successMessage
                )
            } else {
                didApplyPixelOperation = applyLassoFill(
                    to: preferredShape,
                    historyOperationKind: "lasso.fill",
                    successMessage: successMessage
                )
            }
            refreshLightweight()
            if didApplyPixelOperation {
                relayIdeationOperation(.commitSelection(end: end, modifiers: .init(flags: modifiers)))
            }
            return
        }
        // 对于 lasso 且 replace 模式：直接提交平滑后的 lasso 形状。
        // 同时在后台预栅格化成 mask，避免后续自由变形/像素操作再临时现算。
        if currentKind == .lasso, combineMode == .replace, let preferredShape = input.preferredDisplayShape {
            let immediateShape = SelectionShape(
                kind: .lasso,
                bounds: preferredShape.bounds,
                pathPoints: preferredShape.pathPoints
            )

            if immediateShape != previousCommittedShape,
               !checkpointSelectionChangeIfPossible(previousCommittedShape: previousCommittedShape) {
                discardSelectionGesturePreview()
                return
            }

            bootstrap.workspaceStore.updateSelection { selection in
                selection.committedShape = immediateShape
                selection.inProgressShape = nil
                selection.anchorPoint = nil
                selection.activeKind = nil
                selection.activeCombineMode = .replace
            }
            activeLassoRawPoints = []
            activeLassoPreviewPoints = []
            activeLassoBounds = nil
            lassoSamplingDebugPoints = []
            samePathPreviewDebugShape = nil
            samePathCommittedDebugShape = nil
            refreshLightweight()
            recordDrawingActivityIfNeeded()
            showStatus(.init(kind: .success, message: "已更新选区"))

            let polygonShapes = input.polygonShapes
            let capturedPreferredShape = preferredShape
            let capturedCanvasSize = canvasSize
            let capturedIsGeneratorArmed = isGeneratorRegionSelectionArmed
            rasterJobs.submit(.selection) { _ in
                SelectionMaskRasterizer.selectionMaskShape(
                    from: polygonShapes,
                    canvasSize: capturedCanvasSize,
                    preferredDisplayShape: capturedPreferredShape
                )
            } publish: { [weak self] rasterized in
                guard let self else { return }
                guard self.bootstrap.workspaceStore.state.selection.committedShape == immediateShape else { return }
                self.bootstrap.workspaceStore.updateSelection { selection in
                    selection.committedShape = rasterized
                    selection.inProgressShape = nil
                    selection.anchorPoint = nil
                    selection.activeKind = nil
                    selection.activeCombineMode = .replace
                }
                self.refreshLightweight()
                if capturedIsGeneratorArmed {
                    self.isGeneratorRegionSelectionArmed = false
                    self.applyGeneratorToActiveLayer(clearSelectionAfterApply: true)
                }
            }
            relayIdeationOperation(.commitSelection(end: end, modifiers: .init(flags: modifiers)))
            return
        }

        // 同步路径：非 lasso 工具（rectangle/ellipse），直接同步处理
        // lasso 的 add/subtract 也做两步异步
        if currentKind == .lasso, let preferredShape = input.preferredDisplayShape {
            // 增减选时用保存的 base 选区（在 handleSelectionMouseDown 时保存）
            let baseShapeForCombine = pendingCombineBaseShape ?? previousCommittedShape
            pendingCombineBaseShape = nil
            let capturedCombineMode = combineMode

            bootstrap.workspaceStore.updateSelection { selection in
                selection.inProgressShape = preferredShape
                selection.anchorPoint = nil
                selection.activeKind = nil
                selection.activeCombineMode = capturedCombineMode
            }
            activeLassoRawPoints = []
            activeLassoPreviewPoints = []
            activeLassoBounds = nil
            lassoSamplingDebugPoints = []
            samePathPreviewDebugShape = nil
            samePathCommittedDebugShape = nil
            refreshLightweight()
            recordDrawingActivityIfNeeded()
            showStatus(.init(kind: .info, message: "正在更新选区…"))

            let polygonShapes = input.polygonShapes
            let capturedPreferredShape = preferredShape
            let capturedCanvasSize = canvasSize
            let capturedBaseShape = baseShapeForCombine?.clamped(to: canvasSize)
            rasterJobs.submit(.selection) { _ in
                SelectionInputShape.commit(
                    input: SelectionInputShape(
                        polygonShapes: polygonShapes,
                        preferredDisplayShape: capturedPreferredShape
                    ),
                    canvasSize: capturedCanvasSize,
                    mode: capturedCombineMode,
                    baseShape: capturedBaseShape
                )
            } publish: { [weak self] result in
                guard let self else { return }
                guard self.bootstrap.workspaceStore.state.selection.committedShape == previousCommittedShape else { return }
                let nextShape = capturedCombineMode == .add ? result ?? baseShapeForCombine : result
                if nextShape != previousCommittedShape,
                   !self.checkpointSelectionChangeIfPossible(previousCommittedShape: previousCommittedShape) {
                    self.discardSelectionGesturePreview()
                    return
                }
                self.bootstrap.workspaceStore.updateSelection { selection in
                    selection.committedShape = nextShape
                    selection.inProgressShape = nil
                    selection.anchorPoint = nil
                    selection.activeKind = nil
                    selection.activeCombineMode = .replace
                }
                self.refresh()
                self.showStatus(.init(kind: .success, message: "已更新选区"))
            }
            relayIdeationOperation(.commitSelection(end: end, modifiers: .init(flags: modifiers)))
            return
        }

        // 非 lasso 工具（rectangle / ellipse）：两步异步处理，避免主线程卡顿
        // Step 1: 立即提交轻量几何形状（不含 mask），UI 可以立刻渲染选区边框
        let immediateShape = input.preferredDisplayShape.map { preferred in
            SelectionShape(
                kind: preferred.kind,
                bounds: preferred.bounds,
                pathPoints: preferred.pathPoints
            )
        }

        if combineMode == .replace, immediateShape != previousCommittedShape,
           !checkpointSelectionChangeIfPossible(previousCommittedShape: previousCommittedShape) {
            discardSelectionGesturePreview()
            return
        }

        let baseShapeForCombine = combineMode == .replace ? nil : (pendingCombineBaseShape ?? previousCommittedShape)
        pendingCombineBaseShape = nil

        bootstrap.workspaceStore.updateSelection { selection in
            if combineMode == .replace {
                selection.committedShape = immediateShape
            } else {
                // add/subtract：先保持旧选区显示
                selection.committedShape = baseShapeForCombine
            }
            selection.inProgressShape = nil
            selection.anchorPoint = nil
            selection.activeKind = nil
            selection.activeCombineMode = combineMode
        }
        activeLassoRawPoints = []
        activeLassoPreviewPoints = []
        lassoSamplingDebugPoints = []
        samePathPreviewDebugShape = nil
        samePathCommittedDebugShape = nil

        refreshLightweight()
        relayIdeationOperation(.commitSelection(end: end, modifiers: .init(flags: modifiers)))

        let capturedIsGeneratorArmed = isGeneratorRegionSelectionArmed

        if combineMode != .replace {
            showStatus(.init(kind: .info, message: "正在更新选区…"))
        } else if immediateShape == nil {
            showStatus(.init(kind: .info, message: "选区为空"))
        } else {
            recordDrawingActivityIfNeeded()
            showStatus(.init(kind: .success, message: "已更新选区"))
        }

        // Step 2: 后台栅格化 mask
        let polygonShapes = input.polygonShapes
        let capturedPreferredShape = input.preferredDisplayShape
        let capturedCanvasSize = canvasSize
        let capturedBaseShape = baseShapeForCombine?.clamped(to: canvasSize)
        let capturedCombineMode = combineMode
        rasterJobs.submit(.selection) { _ in
            SelectionInputShape.commit(
                input: SelectionInputShape(
                    polygonShapes: polygonShapes,
                    preferredDisplayShape: capturedPreferredShape
                ),
                canvasSize: capturedCanvasSize,
                mode: capturedCombineMode,
                baseShape: capturedBaseShape
            )
        } publish: { [weak self] result in
            guard let self else { return }
            let expectedShape = capturedCombineMode == .replace ? immediateShape : baseShapeForCombine
            guard self.bootstrap.workspaceStore.state.selection.committedShape == expectedShape else { return }
            let nextShape = capturedCombineMode == .add ? result ?? baseShapeForCombine : result
            if capturedCombineMode != .replace, nextShape != previousCommittedShape,
               !self.checkpointSelectionChangeIfPossible(previousCommittedShape: previousCommittedShape) {
                self.discardSelectionGesturePreview()
                return
            }
            self.bootstrap.workspaceStore.updateSelection { selection in
                selection.committedShape = nextShape
                selection.inProgressShape = nil
                selection.anchorPoint = nil
                selection.activeKind = nil
                selection.activeCombineMode = .replace
            }
            self.refreshLightweight()

            if capturedCombineMode != .replace {
                self.showStatus(.init(kind: .success, message: "已更新选区"))
            }

            if capturedIsGeneratorArmed, result != nil {
                self.isGeneratorRegionSelectionArmed = false
                self.applyGeneratorToActiveLayer(clearSelectionAfterApply: true)
            }
        }
    }

    private func discardSelectionGesturePreview() {
        pendingCombineBaseShape = nil
        activeLassoRawPoints = []
        activeLassoPreviewPoints = []
        activeLassoBounds = nil
        lassoSamplingDebugPoints = []
        bootstrap.workspaceStore.updateSelection { selection in
            selection.inProgressShape = nil
            selection.anchorPoint = nil
            selection.activeKind = nil
            selection.activeCombineMode = .replace
        }
        refreshLightweight()
    }
}
