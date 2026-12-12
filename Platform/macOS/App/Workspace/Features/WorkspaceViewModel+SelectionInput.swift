import AppKit
@preconcurrency import Metal

extension WorkspaceViewModel {
    // MARK: - 选区鼠标交互

    func requestMagicWandSelection(
        at point: CanvasPoint,
        modifiers: NSEvent.ModifierFlags
    ) {
        let canvasSize = workspace.document.canvasSize
        guard point.x >= 0, point.y >= 0,
              point.x < Double(canvasSize.width), point.y < Double(canvasSize.height) else {
            return
        }

        rasterJobs.cancel()
        let historyBaseShape = bootstrap.workspaceStore.state.selection.committedShape
        let baseShape = historyBaseShape?.clamped(to: canvasSize)
        let historyBaseMask = SelectionMaskRasterizer.boundedSelectionMask(for: baseShape, canvasSize: canvasSize)
        let mode = resolvedMagicWandSelectionMode(modifiers: modifiers)
        let settings = smartSelectionSettings
        let capturedRevision = canvasContentRevision

        _ = flushBrushEditingBoundary(reason: "magicWandSelection")
            bootstrap.layerSurfaceStore.prepareTextures(
                for: workspace.document,
                metal: bootstrap.metalContext
            )

            let samplingTexture: MTLTexture
            do {
                switch settings.sampleSource {
            case .currentLayer:
                let layerID = workspace.document.activeLayerID
                guard let layer = workspace.document.layer(layerID), layer.isPaintLayer else {
                    showStatus(.init(kind: .info, message: "当前层没有可采样的像素内容"))
                    return
                }
                    samplingTexture = try composites.makeCompositeTexture(
                        layers: [layer],
                        document: workspace.document,
                        waitUntilCompleted: false
                    )
            case .allVisibleLayers:
                    samplingTexture = try composites.makeVisibleCompositeTexture(waitUntilCompleted: false)
                }
            } catch {
                showStatus(.init(kind: .error, message: "无法建立魔棒采样：\(error.localizedDescription)"))
                return
            }

            let textureBox = WorkspaceUncheckedBox(samplingTexture)
            let engineBox = WorkspaceUncheckedBox(bootstrap.magicWandSelectionEngine)
            showStatus(.init(kind: .info, message: "正在按点击颜色建立魔棒选区…"))

            rasterJobs.submit(.refinement) { cancellation in
                Result<SmartSelectionSegmentationResult?, Error> {
                    try engineBox.value.select(
                        texture: textureBox.value,
                        at: point,
                        settings: settings,
                        cancellation: cancellation
                    )
                }
            } publish: { [weak self] result in
                guard let self else { return }
                guard self.bootstrap.workspaceStore.state.selection.committedShape == historyBaseShape else { return }
                guard self.canvasContentRevision == capturedRevision else {
                    self.showStatus(.init(kind: .info, message: "画布已变化，已取消过期魔棒结果"))
                    return
                }

                do {
                    guard let segmented = try result.get() else {
                        self.showStatus(.init(kind: .info, message: "点击位置没有可选择的相近颜色"))
                        return
                    }
                    let incoming = Self.fullCanvasSmartSelectionShape(
                        segmented,
                        canvasSize: canvasSize,
                        lassoPoints: [point]
                    )
                    let nextShape = Self.combinedMagicWandSelectionShape(
                        incomingShape: incoming,
                        canvasSize: canvasSize,
                        mode: mode,
                        baseShape: baseShape,
                        baseMask: historyBaseMask
                    )
                    if nextShape != historyBaseShape,
                       !self.checkpointSelectionChangeIfPossible(previousCommittedShape: historyBaseShape) { return }
                    self.bootstrap.workspaceStore.updateSelection { selection in
                        selection.committedShape = nextShape
                        selection.inProgressShape = nil
                        selection.anchorPoint = nil
                        selection.activeKind = nil
                        selection.activeCombineMode = .replace
                    }
                    self.smartSelectionDisplayMode = .tint
                    self.refreshLightweight()
                    self.recordDrawingActivityIfNeeded()
                    self.showStatus(.init(kind: .success, message: self.magicWandSuccessMessage(for: mode)))
                } catch {
                    self.showStatus(.init(kind: .error, message: error.localizedDescription))
                }
        }
    }

    private func resolvedMagicWandSelectionMode(
        modifiers: NSEvent.ModifierFlags
    ) -> MagicWandSelectionMode {
        let normalized = modifiers.intersection(.deviceIndependentFlagsMask)
        if normalized.contains(.shift), normalized.contains(.option) { return .intersect }
        if normalized.contains(.option) { return .subtract }
        if normalized.contains(.shift) { return .add }
        return smartSelectionSettings.selectionMode
    }

    private func magicWandSuccessMessage(for mode: MagicWandSelectionMode) -> String {
        switch mode {
        case .replace: return "已创建魔棒选区"
        case .add: return "已增加魔棒选区"
        case .subtract: return "已减去魔棒选区"
        case .intersect: return "已保留魔棒交集"
        }
    }

    nonisolated private static func combinedMagicWandSelectionShape(
        incomingShape: SelectionShape, canvasSize: CanvasSize, mode: MagicWandSelectionMode,
        baseShape: SelectionShape?, baseMask: SelectionMaskData?
    ) -> SelectionShape? {
        guard let incoming = incomingShape.maskData else { return baseShape }
        if mode == .replace { return incomingShape.isEmpty ? nil : incomingShape }
        let result = SelectionMaskCombiner.combineBounded(base: baseMask, incoming: incoming.patch,
            canvasWidth: canvasSize.width, canvasHeight: canvasSize.height, mode: mode)
        return result.isEmpty ? nil : result
    }

    nonisolated private static func fullCanvasSmartSelectionShape(
        _ segmented: SmartSelectionSegmentationResult, canvasSize: CanvasSize,
        lassoPoints: [CanvasPoint]
    ) -> SelectionShape {
        var shape = SelectionShape.mask(canvasWidth: canvasSize.width, canvasHeight: canvasSize.height,
            patch: .init(originX: segmented.originX, originY: segmented.originY,
                width: segmented.width, height: segmented.height, alphaBytes: Data(segmented.alphaBytes)))
        shape.pathPoints = lassoPoints
        return shape
    }

    func handleSelectionMouseDown(at point: CanvasPoint, modifiers: NSEvent.ModifierFlags) -> SelectionMouseDownAction {
        guard !isWorkflowAdjustmentActive else { return .idle }
        let normalized = modifiers.intersection(.deviceIndependentFlagsMask)
        let hasModifier = normalized.contains(.shift) || normalized.contains(.option) || preferredSelectionCombineMode != .replace

        if workspace.toolSession.activeTool == .smartSelection {
            requestMagicWandSelection(at: point, modifiers: modifiers)
            return .idle
        }

        if workspace.toolSession.activeTool == .polygonSelection {
            if polygonSelectionState.phase == .building {
                return .idle
            }

            if hasModifier {
                return .idle
            }

            if let committed = bootstrap.workspaceStore.state.selection.committedShape, committed.contains(point) {
                rasterJobs.cancel()
                pendingCombineMode = nil
                selectionMoveBaseShape = committed
                selectionMoveAccumulatedDelta = CanvasPoint(x: 0, y: 0)
                selectionMovePreviewOffset = CanvasPoint(x: 0, y: 0)
                return .beginMoving
            }

            return .idle
        }

        if workspace.toolSession.activeTool == .lassoFill {
            rasterJobs.cancel()
            pendingCombineMode = SelectionGestureGeometry.selectionCombineMode(for: .lasso, preferred: preferredSelectionCombineMode, modifiers: .init(flags: normalized))
            pendingCombineBaseShape = nil
            activeLassoRawPoints = []
            activeLassoPreviewPoints = []
            lassoSamplingDebugPoints = []
            samePathPreviewDebugShape = nil
            samePathCommittedDebugShape = nil
            selectionMoveBaseShape = nil
            selectionMoveAccumulatedDelta = CanvasPoint(x: 0, y: 0)
            bootstrap.workspaceStore.updateSelection { selection in
                selection.committedShape = nil
                selection.inProgressShape = nil
                selection.anchorPoint = nil
                selection.activeKind = nil
                selection.activeCombineMode = .replace
            }
            beginSelection(kind: .lasso, at: point, modifiers: modifiers)
            return .beginDrawing
        }

        if workspace.toolSession.activeTool == .textureFill {
            rasterJobs.cancel()
            pendingCombineMode = nil
            pendingCombineBaseShape = nil
            activeLassoRawPoints = []
            activeLassoPreviewPoints = []
            activeLassoBounds = nil
            lassoSamplingDebugPoints = []
            samePathPreviewDebugShape = nil
            samePathCommittedDebugShape = nil
            selectionMoveBaseShape = nil
            selectionMoveAccumulatedDelta = CanvasPoint(x: 0, y: 0)
            selectionMovePreviewOffset = CanvasPoint(x: 0, y: 0)
            bootstrap.workspaceStore.updateSelection { selection in
                selection.committedShape = nil
                selection.inProgressShape = nil
                selection.anchorPoint = nil
                selection.activeKind = nil
                selection.activeCombineMode = .replace
            }
            return beginTextureFillGesture(at: point) ? .beginDrawing : .idle
        }

        if hasModifier {
            // 增减选：保存当前选区作为 base，开始画新选区
            rasterJobs.cancel()
            selectionMoveBaseShape = nil
            pendingCombineBaseShape = bootstrap.workspaceStore.state.selection.committedShape
            let kind = selectionKindForActiveTool()
            // 在 beginSelection 之前计算并保存 combineMode，因为 commitSelection 时 modifiers 可能已松开
            pendingCombineMode = SelectionGestureGeometry.selectionCombineMode(for: kind, preferred: preferredSelectionCombineMode, modifiers: .init(flags: normalized))
            beginSelection(kind: kind, at: point, modifiers: modifiers)
            return .beginDrawing
        }

        if let committed = bootstrap.workspaceStore.state.selection.committedShape {
            if committed.contains(point) {
                rasterJobs.cancel()
                pendingCombineMode = nil
                selectionMoveBaseShape = committed
                selectionMoveAccumulatedDelta = CanvasPoint(x: 0, y: 0)
                selectionMovePreviewOffset = CanvasPoint(x: 0, y: 0)
                return .beginMoving
            } else {
                rasterJobs.cancel()
                pendingCombineMode = nil
                pendingCombineBaseShape = nil
                activeLassoRawPoints = []
                activeLassoPreviewPoints = []
                lassoSamplingDebugPoints = []
                samePathPreviewDebugShape = nil
                samePathCommittedDebugShape = nil
                selectionMoveBaseShape = nil
                selectionMoveAccumulatedDelta = CanvasPoint(x: 0, y: 0)
                selectionMovePreviewOffset = CanvasPoint(x: 0, y: 0)
                let kind = selectionKindForActiveTool()
                beginSelection(kind: kind, at: point, modifiers: modifiers)
                return .beginDrawing
            }
        }

        pendingCombineMode = nil
        pendingCombineBaseShape = nil
        selectionMovePreviewOffset = CanvasPoint(x: 0, y: 0)
        let kind = selectionKindForActiveTool()
        beginSelection(kind: kind, at: point, modifiers: modifiers)
        return .beginDrawing
    }

    private func selectionKindForActiveTool() -> SelectionShapeKind {
        switch workspace.toolSession.activeTool {
        case .ellipseSelection: return .ellipse
        case .lassoSelection, .lassoFill, .textureFill: return .lasso
        default: return .rectangle
        }
    }
}
