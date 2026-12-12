import AppKit
@preconcurrency import Metal

extension WorkspaceViewModel {
    private var textureFillGestureState: TextureFillGestureState? {
        get { editingSessions.textureFillGestureState }
        set { editingSessions.textureFillGestureState = newValue }
    }

    private var textureAdjustmentOriginal: MTLTexture? {
        get { editingSessions.textureAdjustmentOriginal }
        set { editingSessions.textureAdjustmentOriginal = newValue }
    }

    private var textureAdjustmentInitialFill: RecentTextureFill? {
        get { editingSessions.textureAdjustmentInitialFill }
        set { editingSessions.textureAdjustmentInitialFill = newValue }
    }

    var canAdjustRecentTextureFill: Bool {
        get { editingSessions.canAdjustRecentTextureFill }
        set { editingSessions.canAdjustRecentTextureFill = newValue }
    }

    var textureAdjustmentSettings: TextureFillTipSettings? {
        get { editingSessions.textureAdjustmentSettings }
        set { editingSessions.textureAdjustmentSettings = newValue }
    }

    var textureAdjustmentError: String? {
        get { editingSessions.textureAdjustmentError }
        set { editingSessions.textureAdjustmentError = newValue }
    }

    var isTextureAdjustmentComputing: Bool {
        get { editingSessions.isTextureAdjustmentComputing }
        set { editingSessions.isTextureAdjustmentComputing = newValue }
    }

    private var recentTextureFill: RecentTextureFill? {
        get { editingSessions.recentTextureFill }
        set { editingSessions.recentTextureFill = newValue }
    }

    func beginTextureFillGesture(at point: CanvasPoint) -> Bool {
        guard let layerID = bootstrap.interactionController.activeEditableLayerID() else {
            showStatus(.init(kind: .info, message: "当前图层已锁定"))
            resetTextureFillGesture(reason: "beginLockedLayer")
            return false
        }

        guard finishBrushWorkBeforePixelEdit(reason: "beginTextureFillGesture") else { return false }

        guard
            let surfaceID = bootstrap.layerSurfaceStore.surfaceID(for: layerID),
            let texture = bootstrap.layerSurfaceStore.readTexture(for: surfaceID)
        else {
            showStatus(.init(kind: .error, message: "无法访问当前图层"))
            resetTextureFillGesture(reason: "beginMissingSurface")
            return false
        }

        guard let baseTexture = makePixelEditTextureCopy(from: texture) else {
            showStatus(.init(kind: .error, message: "无法准备纹理填充，画布未改变"))
            resetTextureFillGesture(reason: "beginCopyFailed")
            return false
        }

        let tipSettings = workspace.toolSession.textureFillTip
        let drawingBrush = workspace.toolSession.textureFillBrushOverride
            ?? workspace.toolSession.drawingBrush
        let resolvedColor = resolvedGeneratorColor(from: workspace.toolSession.selectedColor)
            .withAlpha(workspace.toolSession.selectedColor.alpha * min(max(drawingBrush.opacity, 0), 1))
        textureFillSeedSequence &+= 1
        textureFillGestureState = TextureFillGestureState(
            layerID: layerID,
            surfaceID: surfaceID,
            anchorPoint: point,
            sessionSeed: TextureFillProceduralField.sessionSeed(
                anchorPoint: point,
                sequence: textureFillSeedSequence
            ),
            baseTexture: baseTexture,
            rawEdgePoints: [point],
            tipSettings: tipSettings,
            brush: drawingBrush,
            color: resolvedColor
        )
        bootstrap.workspaceStore.updateSelection { selection in
            selection.inProgressShape = nil
        }
        refreshSelectionOverlayOnly()
        return true
    }

    func resetTextureFillGesture(reason: String) {
        _ = reason
        guard textureFillGestureState != nil else { return }
        textureFillGestureState = nil
        bootstrap.workspaceStore.updateSelection { selection in
            selection.inProgressShape = nil
        }
        refreshSelectionOverlayOnly()
    }

    private func updateTextureFillPreviewSelection(from state: TextureFillGestureState) {
        let canvasSize = workspace.document.canvasSize
        let previewShape = textureFillLiveSelectionShape(
            from: state.rawEdgePoints,
            canvasSize: canvasSize
        )
        bootstrap.workspaceStore.updateSelection { selection in
            selection.inProgressShape = previewShape
        }
        refreshSelectionOverlayOnly()
    }

    func updateTextureFillGesture(to point: CanvasPoint) {
        guard var state = textureFillGestureState else { return }

        if let previousEdgePoint = state.lastEdgePoint {
            guard textureFillDistance(from: previousEdgePoint, to: point) >= Self.textureFillMinimumSliceDistance else {
                return
            }

            let didRender = renderTextureFillSlice(
                TextureFillSlice(
                    anchorPoint: state.anchorPoint,
                    previousEdgePoint: previousEdgePoint,
                    currentEdgePoint: point
                ),
                state: &state
            )
            state.lastEdgePoint = point
            state.rawEdgePoints.append(point)
            textureFillGestureState = state
            if didRender {
                updateTextureFillPreviewSelection(from: state)
            }
            return
        }

        guard textureFillDistance(from: state.anchorPoint, to: point) >= Self.textureFillMinimumSliceDistance else {
            return
        }

        state.lastEdgePoint = point
        state.rawEdgePoints.append(point)
        textureFillGestureState = state
        updateTextureFillPreviewSelection(from: state)
    }

    func updateTextureFillGesture(to points: [CanvasPoint]) {
        guard var state = textureFillGestureState else { return }

        var slices: [TextureFillSlice] = []
        slices.reserveCapacity(points.count)

        for point in points {
            if let previousEdgePoint = state.lastEdgePoint {
                guard textureFillDistance(from: previousEdgePoint, to: point) >= Self.textureFillMinimumSliceDistance else {
                    continue
                }

                slices.append(
                    TextureFillSlice(
                        anchorPoint: state.anchorPoint,
                        previousEdgePoint: previousEdgePoint,
                        currentEdgePoint: point
                    )
                )
                state.lastEdgePoint = point
                state.rawEdgePoints.append(point)
                continue
            }

            guard textureFillDistance(from: state.anchorPoint, to: point) >= Self.textureFillMinimumSliceDistance else {
                continue
            }

            state.lastEdgePoint = point
            state.rawEdgePoints.append(point)
        }

        let didRender = slices.isEmpty == false
            ? renderTextureFillSliceBatch(slices, state: &state)
            : false
        textureFillGestureState = state
        if didRender {
            updateTextureFillPreviewSelection(from: state)
        }
    }

    func commitTextureFillGesture(
        at point: CanvasPoint,
        modifiers: NSEvent.ModifierFlags
    ) -> Bool {
        guard var state = textureFillGestureState else { return false }
        defer { resetTextureFillGesture(reason: "commit") }

        if let previousEdgePoint = state.lastEdgePoint,
           textureFillDistance(from: previousEdgePoint, to: point) >= Self.textureFillMinimumSliceDistance {
            state.renderedSliceCount += 1
            state.rawEdgePoints.append(point)
        }

        guard state.renderedSliceCount > 0 else {
            return false
        }

        guard let resultTexture = prepareTextureFillFinalResult(from: state) else {
            showStatus(.init(kind: .error, message: "纹理填充未完成，画布和历史记录未改变"))
            return false
        }
        if retainsEditableFillParameters, let base = state.baseTexture {
            let input = WorkspaceUncheckedBox((state, base, resultTexture, bootstrap.textureSerializer))
            let alphaLocked = layerTransparentPixelLockEnabled(state.layerID)
            prepareDocumentEdit(workingBytes: base.width * base.height * workspace.document.colorStandard.pixelFormat.encoding.bytesPerPixel * 3,
                message: "正在保留纹理源素材，可按 Esc 取消") { cancellation in
                    try cancellation.check()
                    let content = try EditableLayerCapture.texture(state: input.value.0,
                        source: input.value.3.snapshot(texture: input.value.1), alphaLocked: alphaLocked)
                    try cancellation.check()
                    return content
                } publish: { [weak self] content in
                    _ = self?.publishTextureFill(input.value.0, resultTexture: input.value.2, editableContent: content)
                }
            return isPreparingDocumentEdit
        }
        return publishTextureFill(state, resultTexture: resultTexture, editableContent: nil)
    }

    private func publishTextureFill(_ state: TextureFillGestureState, resultTexture: MTLTexture,
                                    editableContent: EditableLayerContent?) -> Bool {
        if let editableContent, !ensureDocumentResourceBudget(additionalEditableSources: editableContent.assets, action: "保留纹理源素材") { return false }
        guard checkpointHistoryIfPossible(
            operationKind: "textureFill.drag",
            candidateChangedLayerIDs: [state.layerID],
            additionalOperationKinds: ["textureFillSliceRenderer"],
            captureMode: .inPlaceChangedLayers([state.layerID]),
            workspaceOverride: workspaceSnapshotClearingSelection(
                from: bootstrap.workspaceStore.state
            )
        ) else { return false }

        // Rendering and history capture have succeeded. Publishing needs no further GPU work.
        bootstrap.layerSurfaceStore.swapTexture(for: state.surfaceID, with: resultTexture)
        if let editableContent { setEditableContent(editableContent, layerID: state.layerID) }
        bootstrap.layerSurfaceStore.compactTexture(for: state.surfaceID)
        thumbnails.invalidate(state.layerID)
        bootstrap.strokeEngine.resetBrushPipelineState()
        clearRecentBrushAdjustmentState()
        noteCanvasContentChanged(changedLayerIDs: [state.layerID])
        refresh(invalidatedLayerIDs: [state.layerID])
        recordDrawingActivityIfNeeded()
        recentTextureFill = RecentTextureFill(state: state, revision: documentChangeRevision)
        canAdjustRecentTextureFill = true
        showStatus(.init(kind: .success, message: "已填充纹理区域，可在上方调整本次填充"))
        return true
    }

    @discardableResult
    private func renderTextureFillSlice(
        _ slice: TextureFillSlice,
        state: inout TextureFillGestureState
    ) -> Bool {
        renderTextureFillSliceBatch([slice], state: &state)
    }

    @discardableResult
    private func renderTextureFillSliceBatch(
        _ slices: [TextureFillSlice],
        state: inout TextureFillGestureState
    ) -> Bool {
        guard !slices.isEmpty else { return false }
        state.renderedSliceCount += slices.count
        return true
    }

    private func prepareTextureFillFinalResult(from state: TextureFillGestureState) -> MTLTexture? {
        guard bootstrap.layerSurfaceStore.readTexture(for: state.surfaceID) != nil,
              let baseTexture = state.baseTexture,
              let replayTexture = makePixelEditTextureCopy(from: baseTexture) else { return nil }

        let rendered: Bool
        if state.tipSettings.sourceSemantic == .importedImage {
            rendered = applyTextureFillImportedFinalField(replayTexture: replayTexture, state: state)
        } else {
            rendered = applyTextureFillBrushFinalField(replayTexture: replayTexture, state: state)
        }
        return rendered ? replayTexture : nil
    }

    private func applyTextureFillBrushFinalField(
        replayTexture: MTLTexture,
        state: TextureFillGestureState
    ) -> Bool {
        guard let materialAlphaBytes = StageOneBrushPreviewRasterizer.materialFieldAlphaBytes(
            for: state.brush,
            resolution: 384
        ) else {
            return false
        }
        return applyTextureFillMaterialFinalField(
            replayTexture: replayTexture,
            state: state,
            materialTextureData: Data(materialAlphaBytes)
        )
    }

    private func applyTextureFillImportedFinalField(
        replayTexture: MTLTexture,
        state: TextureFillGestureState
    ) -> Bool {
        guard let stampMaskData = state.tipSettings.customTipMaskData else {
            return false
        }
        return applyTextureFillMaterialFinalField(
            replayTexture: replayTexture,
            state: state,
            materialTextureData: stampMaskData
        )
    }

    private func applyTextureFillMaterialFinalField(
        replayTexture: MTLTexture,
        state: TextureFillGestureState,
        materialTextureData: Data
    ) -> Bool {
        let canvasSize = CanvasSize(width: replayTexture.width, height: replayTexture.height)
        guard let smoothShape = SelectionMaskRasterizer.textureFillSmoothFinalSelectionShape(
            from: state.rawEdgePoints,
            anchorPoint: state.anchorPoint,
            canvasSize: canvasSize
        ) else {
            return false
        }

        let minX = max(Int(smoothShape.bounds.minX.rounded(.down)), 0)
        let minY = max(Int(smoothShape.bounds.minY.rounded(.down)), 0)
        let maxX = min(Int(smoothShape.bounds.maxX.rounded(.up)), replayTexture.width)
        let maxY = min(Int(smoothShape.bounds.maxY.rounded(.up)), replayTexture.height)
        guard minX < maxX, minY < maxY else {
            return false
        }

        let boundedMask = SelectionMaskRasterizer.selectionMaskRegion(
            for: smoothShape,
            canvasSize: canvasSize,
            originX: minX,
            originY: minY,
            width: maxX - minX,
            height: maxY - minY
        )
        guard boundedMask.width > 0, boundedMask.height > 0, boundedMask.alphaBytes.contains(where: { $0 != 0 }) else {
            return false
        }

        let alphaLockTexture = layerTransparentPixelLockEnabled(state.layerID) ? state.baseTexture : nil
        guard alphaLockTexture != nil || !layerTransparentPixelLockEnabled(state.layerID) else {
            return false
        }
        guard let commandBuffer = bootstrap.metalContext.commandQueue.makeCommandBuffer() else {
            return false
        }

        let renderPassDescriptor = MTLRenderPassDescriptor()
        renderPassDescriptor.colorAttachments[0].texture = replayTexture
        renderPassDescriptor.colorAttachments[0].loadAction = .load
        renderPassDescriptor.colorAttachments[0].storeAction = .store

        guard bootstrap.selectionFillRenderer.encode(
            into: renderPassDescriptor,
            commandBuffer: commandBuffer,
            canvasSize: canvasSize,
            selectionMaskOriginX: boundedMask.originX,
            selectionMaskOriginY: boundedMask.originY,
            selectionMaskWidth: boundedMask.width,
            selectionMaskHeight: boundedMask.height,
            selectionMaskAlphaBytes: boundedMask.alphaBytes,
            fillCenter: state.anchorPoint,
            color: state.color,
            paintJitterAmount: state.tipSettings.paintJitterAmount,
            paintContrastAmount: state.brush.effectivePaintContrastAmount,
            distortionAmount: 0,
            alphaLockTexture: alphaLockTexture,
            materialTextureData: materialTextureData,
            materialScale: state.tipSettings.materialScale,
            materialCoverage: state.tipSettings.coverage,
            materialVariation: state.tipSettings.variation,
            materialSeed: state.sessionSeed,
            materialAngleRadians: SelectionMaskRasterizer.textureFillMaterialAngle(from: state.rawEdgePoints),
            materialArrangement: state.tipSettings.arrangement
        ) else { return false }

        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        guard commandBuffer.status == .completed else { return false }
#if DEBUG
        guard !debugRejectsPixelEditCompletion else { return false }
#endif
        return true
    }

    private func textureFillLiveSelectionShape(
        from rawEdgePoints: [CanvasPoint],
        canvasSize: CanvasSize
    ) -> SelectionShape? {
        guard rawEdgePoints.count >= 3 else {
            return nil
        }

        return SelectionShape(
            kind: .lasso,
            bounds: CanvasRect.bounding(points: rawEdgePoints),
            pathPoints: rawEdgePoints
        ).clamped(to: canvasSize)
    }

    func finishBrushWorkBeforePixelEdit(reason: String) -> Bool {
        _ = flushBrushEditingBoundary(reason: reason)
        guard straightLineState.phase != .pending,
              !bootstrap.strokeEngine.hasPendingBrushWork,
              !bootstrap.strokeEngine.hasPendingBrushCommitJobs else {
            showStatus(.init(kind: .error, message: "笔触尚未成功提交，已保留输入并取消像素编辑，请稍后重试"))
            return false
        }
        return true
    }

    func makePixelEditTextureCopy(from sourceTexture: MTLTexture) -> MTLTexture? {
#if DEBUG
        guard !debugPreventsPixelEditPreparation else { return nil }
#endif
        let workingBytes = sourceTexture.width * sourceTexture.height * (sourceTexture.pixelFormat == .rgba16Float ? 8 : 4)
        guard ensureDocumentResourceBudget(additionalWorkingBytes: workingBytes, action: "准备像素编辑") else {
            return nil
        }
        guard let copyTexture = bootstrap.layerSurfaceStore.makeTexture(
            width: sourceTexture.width,
            height: sourceTexture.height,
            pixelFormat: sourceTexture.pixelFormat,
            usage: [.shaderRead, .shaderWrite, .renderTarget],
            storageMode: .private,
            metal: bootstrap.metalContext
        ) else {
            return nil
        }

        guard bootstrap.layerSurfaceStore.copyTextures(
            [(sourceTexture, copyTexture)], metal: bootstrap.metalContext
        ) else { return nil }
        return copyTexture
    }

    private func textureFillDistance(from start: CanvasPoint, to end: CanvasPoint) -> Double {
        hypot(end.x - start.x, end.y - start.y)
    }
}

// Interaction workflows reuse the existing document and rendering transactions.
struct RecentTextureFill {
    var state: TextureFillGestureState
    var revision: UInt64
}

extension WorkspaceViewModel {
    func beginRecentTextureAdjustment() {
        if workspace.document.layer(workspace.document.activeLayerID)?.editableContent != nil {
            beginEditableLayer(workspace.document.activeLayerID); return
        }
        guard let recent = recentTextureFill, recent.revision == documentChangeRevision,
              workspace.document.activeLayerID == recent.state.layerID,
              let original = bootstrap.layerSurfaceStore.readTexture(for: recent.state.surfaceID) else {
            discardRecentTextureFill(); return
        }
        // Sparse backing storage belongs to the surface resource, not the MTLTexture.
        // Replacing that resource must not invalidate our cancel/undo baseline.
        guard let copy = makePixelEditTextureCopy(from: original) else {
            showStatus(.init(kind: .error, message: "无法准备纹理调整，原始填充未改变")); return
        }
        textureAdjustmentOriginal = copy
        textureAdjustmentInitialFill = recent
        textureAdjustmentError = nil
        textureAdjustmentSettings = recent.state.tipSettings
    }

    func updateRecentTextureAdjustment(settings: TextureFillTipSettings, reroll: Bool = false) {
        guard var recent = recentTextureFill, textureAdjustmentSettings != nil,
              recent.revision == documentChangeRevision else { return }
        recent.state.tipSettings = settings
        if reroll { recent.state.sessionSeed &+= 1 }
        recentTextureFill = recent
        textureAdjustmentSettings = settings
        isTextureAdjustmentComputing = true
        textureAdjustmentError = nil
        let state = WorkspaceUncheckedBox(recent.state)
        let renderer = textureAdjustmentRenderer
        let alphaLocked = layerTransparentPixelLockEnabled(recent.state.layerID)
        let generation = documentRenderGeneration
        let revision = documentChangeRevision
        textureAdjustmentCoordinator.submit { token in
            guard let base = state.value.baseTexture else { throw CanvasResourceError(message: "纹理底稿已失效") }
            let size = CanvasSize(width: base.width, height: base.height)
            guard let shape = SelectionMaskRasterizer.textureFillSmoothFinalSelectionShape(from: state.value.rawEdgePoints,
                anchorPoint: state.value.anchorPoint, canvasSize: size) else { throw CanvasResourceError(message: "纹理区域无效") }
            try token.check()
            let minX = max(0, Int(floor(shape.bounds.minX))), minY = max(0, Int(floor(shape.bounds.minY)))
            let mask = SelectionMaskRasterizer.selectionMaskRegion(for: shape, canvasSize: size, originX: minX, originY: minY,
                width: min(size.width, Int(ceil(shape.bounds.maxX))) - minX,
                height: min(size.height, Int(ceil(shape.bounds.maxY))) - minY)
            try token.check()
            return WorkspaceUncheckedBox(try renderer.render(state: state.value, mask: mask,
                angle: SelectionMaskRasterizer.textureFillMaterialAngle(from: state.value.rawEdgePoints), alphaLocked: alphaLocked, cancellation: token))
        } completion: { [weak self] result in
            guard let self, self.textureAdjustmentSettings != nil,
                  self.documentRenderGeneration == generation, self.documentChangeRevision == revision else { return }
            self.isTextureAdjustmentComputing = false
            switch result {
            case .success(let texture):
                self.bootstrap.layerSurfaceStore.swapTexture(for: state.value.surfaceID, with: texture.value)
                self.canvasContentRevision &+= 1
                self.refresh(invalidatedLayerIDs: [state.value.layerID])
                self.scheduleNavigatorPreviewRefresh()
            case .failure(let error):
                self.textureAdjustmentError = error.localizedDescription
                self.showStatus(.init(kind: .error, message: "调整未完成：\(error.localizedDescription)；可重试或取消"))
            }
        }
    }

    func finishRecentTextureAdjustment(apply: Bool) {
        guard !apply || (!isTextureAdjustmentComputing && textureAdjustmentError == nil) else { return }
        textureAdjustmentCoordinator.cancel()
        isTextureAdjustmentComputing = false
        guard let recent = recentTextureFill, let original = textureAdjustmentOriginal else { return }
        if apply {
            guard let preview = bootstrap.layerSurfaceStore.readTexture(for: recent.state.surfaceID) else { return }
            bootstrap.layerSurfaceStore.swapTexture(for: recent.state.surfaceID, with: original)
            // Capture the completed fill once; slider previews never enter history.
            guard checkpointHistoryIfPossible(operationKind: "fill.adjust", candidateChangedLayerIDs: [recent.state.layerID],
                captureMode: .inPlaceChangedLayers([recent.state.layerID])) else {
                bootstrap.layerSurfaceStore.swapTexture(for: recent.state.surfaceID, with: preview)
                return
            }
            bootstrap.layerSurfaceStore.swapTexture(for: recent.state.surfaceID, with: preview)
            textureAdjustmentSettings = nil
            textureAdjustmentOriginal = nil
            noteCanvasContentChanged(changedLayerIDs: [recent.state.layerID])
        } else {
            bootstrap.layerSurfaceStore.swapTexture(for: recent.state.surfaceID, with: original)
            recentTextureFill = textureAdjustmentInitialFill
            textureAdjustmentInitialFill = nil
            textureAdjustmentOriginal = nil
            textureAdjustmentSettings = nil
            canAdjustRecentTextureFill = recentTextureFill != nil
            canvasContentRevision &+= 1
        }
        refresh(invalidatedLayerIDs: [recent.state.layerID])
        scheduleNavigatorPreviewRefresh()
    }

    func discardRecentTextureFill() {
        textureAdjustmentCoordinator.cancel()
        isTextureAdjustmentComputing = false
        textureAdjustmentInitialFill = nil
        recentTextureFill = nil
        textureAdjustmentSettings = nil
        textureAdjustmentOriginal = nil
        canAdjustRecentTextureFill = false
    }
}
