import AppKit
@preconcurrency import Metal

extension WorkspaceViewModel {
    func deleteSelectionContents() {
        guard let selectionShape = workspace.selection.committedShape else {
            showStatus(.init(kind: .info, message: "没有可删除的选区"))
            return
        }
        _ = applyPixelOperation(
            to: selectionShape,
            operation: .clear,
            historyOperationKind: "selection.erase",
            successMessage: "已删除选区内容"
        )
    }

    func deleteSelectionOrActiveLayer() {
        if workspace.selection.committedShape != nil {
            deleteSelectionContents()
        } else {
            showStatus(.init(kind: .info, message: "没有选区；请在图层面板中明确删除图层"))
        }
    }

    func fillSelectionContents() {
        guard let selectionShape = workspace.selection.committedShape else {
            showStatus(.init(kind: .info, message: "没有可填充的选区"))
            return
        }
        _ = applyPixelOperation(
            to: selectionShape,
            operation: .fill(premultipliedPixel(from: workspace.toolSession.selectedColor)),
            historyOperationKind: "selection.fill",
            successMessage: "已填充选区"
        )
    }

    func fillLassoContents() {
        guard let selectionShape = workspace.selection.committedShape else {
            showStatus(.init(kind: .info, message: "没有可填充的选区"))
            return
        }

        guard selectionShape.containsLassoContent else {
            showStatus(.init(kind: .info, message: "当前选区不是套索"))
            return
        }

        _ = applyLassoFill(
            to: selectionShape,
            historyOperationKind: "lasso.fill",
            successMessage: "已填充选区"
        )
    }

    private func fillCurrentSelectionWithForegroundColorShortcut() {
        guard let selectionShape = workspace.selection.committedShape else {
            showStatus(.init(kind: .info, message: "没有可填充的选区"))
            return
        }

        _ = applyPixelOperation(
            to: selectionShape,
            operation: .fill(premultipliedPixel(from: workspace.toolSession.selectedColor)),
            historyOperationKind: "selection.fill",
            successMessage: "已填充选区"
        )
    }

    func fillLegalPixelsWithForegroundColorShortcut() {
        if workspace.selection.committedShape != nil {
            fillCurrentSelectionWithForegroundColorShortcut()
            return
        }

        fillActiveLayerOpaquePixelsWithForegroundColor()
    }

    private func fillActiveLayerOpaquePixelsWithForegroundColor() {
        guard let layerID = bootstrap.interactionController.activeEditableLayerID() else {
            showStatus(.init(kind: .info, message: "当前图层已锁定"))
            return
        }

        if bootstrap.layerSurfaceStore.isKnownTransparent(layerID: layerID) {
            showStatus(.init(kind: .info, message: "当前图层没有可填充的不透明像素"))
            return
        }

        let canvasSize = workspace.document.canvasSize
        guard canvasSize.width > 0, canvasSize.height > 0 else {
            showStatus(.init(kind: .info, message: "画布为空"))
            return
        }

        let fullCanvasSelection = SelectionShape(
            kind: .rectangle,
            bounds: CanvasRect(
                origin: .init(x: 0, y: 0),
                size: .init(x: Double(canvasSize.width), y: Double(canvasSize.height))
            ),
            pathPoints: []
        )
        _ = applyPixelOperation(
            to: fullCanvasSelection,
            operation: .fill(premultipliedPixel(from: workspace.toolSession.selectedColor)),
            historyOperationKind: "layerOpaque.fill",
            successMessage: "已填充当前图层不透明像素",
            preservesExistingAlpha: true
        )
    }

    func eraseLassoContents() {
        guard let selectionShape = workspace.selection.committedShape else {
            showStatus(.init(kind: .info, message: "没有可擦除的选区"))
            return
        }

        guard selectionShape.containsLassoContent else {
            showStatus(.init(kind: .info, message: "当前选区不是套索"))
            return
        }

        _ = applyPixelOperation(
            to: selectionShape,
            operation: .clear,
            historyOperationKind: "lasso.erase",
            successMessage: "已删除选区内容"
        )
    }

    func premultipliedPixel(from color: RGBAColor) -> RGBAColor {
        let linear = LinearPremultipliedColor(srgb: color)
        return RGBAColor(
            red: linear.red, green: linear.green, blue: linear.blue, alpha: linear.alpha
        )
    }

    enum SelectionPixelOperation {
        case clear
        case fill(RGBAColor)
    }

    private func renderInput(for operation: SelectionPixelOperation) -> (
        mode: SelectionPixelOperationRenderMode,
        premultipliedColor: RGBAColor
    ) {
        switch operation {
        case .clear:
            return (.clear, RGBAColor(red: 0, green: 0, blue: 0, alpha: 0))
        case .fill(let fillPixel):
            return (.fill, fillPixel)
        }
    }

    @discardableResult
    func applyLassoFill(
        to selectionShape: SelectionShape,
        historyOperationKind: String,
        successMessage: String
    ) -> Bool {
        guard finishBrushWorkBeforePixelEdit(reason: historyOperationKind) else { return false }
        guard let layerID = bootstrap.interactionController.activeEditableLayerID() else {
            showStatus(.init(kind: .info, message: "当前图层已锁定"))
            return false
        }

        guard
            let surfaceID = bootstrap.layerSurfaceStore.surfaceID(for: layerID),
            let texture = bootstrap.layerSurfaceStore.readTexture(for: surfaceID)
        else {
            showStatus(.init(kind: .error, message: "无法访问当前图层"))
            return false
        }

        let clampedSelection = selectionShape.clamped(
            to: CanvasSize(width: texture.width, height: texture.height)
        )
        guard !clampedSelection.isEmpty else {
            showStatus(.init(kind: .info, message: "选区为空"))
            return false
        }

        let minX = max(Int(clampedSelection.bounds.minX.rounded(.down)), 0)
        let minY = max(Int(clampedSelection.bounds.minY.rounded(.down)), 0)
        let maxX = min(Int(clampedSelection.bounds.maxX.rounded(.up)), texture.width)
        let maxY = min(Int(clampedSelection.bounds.maxY.rounded(.up)), texture.height)
        guard minX < maxX, minY < maxY else {
            showStatus(.init(kind: .info, message: "选区为空"))
            return false
        }

        let selectionMaskRegion = SelectionMaskRasterizer.selectionMaskRegion(
            for: clampedSelection,
            canvasSize: CanvasSize(width: texture.width, height: texture.height),
            originX: minX,
            originY: minY,
            width: maxX - minX,
            height: maxY - minY
        )
        let lassoFillCenter: CanvasPoint = {
            if let firstPoint = clampedSelection.pathPoints.first {
                return firstPoint
            }
            for component in clampedSelection.flattenedComponents() {
                if let firstPoint = component.shape.pathPoints.first {
                    return firstPoint
                }
            }
            return CanvasPoint(
                x: clampedSelection.bounds.origin.x + (clampedSelection.bounds.size.x * 0.5),
                y: clampedSelection.bounds.origin.y + (clampedSelection.bounds.size.y * 0.5)
            )
        }()

        let region = PixelRegion(originX: minX, originY: minY, width: maxX - minX, height: maxY - minY)
#if DEBUG
        guard !debugPreventsPixelEditPreparation else { return false }
#endif
        let stagedEdit: StageOneLayerSurfaceStore.StagedPixelEdit
        do {
            stagedEdit = try bootstrap.layerSurfaceStore.preparePixelEdit(for: surfaceID, region: region)
        } catch {
            showStatus(.init(kind: .error, message: error.localizedDescription))
            return false
        }
        let alphaLockTexture = layerTransparentPixelLockEnabled(layerID) ? texture : nil

        guard let commandBuffer = bootstrap.metalContext.commandQueue.makeCommandBuffer() else {
            showStatus(.init(kind: .error, message: "无法创建填充命令缓冲"))
            return false
        }

        let renderPassDescriptor = MTLRenderPassDescriptor()
        renderPassDescriptor.colorAttachments[0].texture = stagedEdit.texture
        renderPassDescriptor.colorAttachments[0].loadAction = .load
        renderPassDescriptor.colorAttachments[0].storeAction = .store

        guard bootstrap.selectionFillRenderer.encode(
            into: renderPassDescriptor,
            commandBuffer: commandBuffer,
            canvasSize: CanvasSize(width: texture.width, height: texture.height),
            selectionMaskOriginX: selectionMaskRegion.originX,
            selectionMaskOriginY: selectionMaskRegion.originY,
            selectionMaskWidth: selectionMaskRegion.width,
            selectionMaskHeight: selectionMaskRegion.height,
            selectionMaskAlphaBytes: selectionMaskRegion.alphaBytes,
            fillCenter: lassoFillCenter,
            color: resolvedFillToolColor(from: workspace.toolSession.selectedColor),
            paintJitterAmount: isSimplePainting ? 0 : displayedPaintJitterAmount,
            paintContrastAmount: isSimplePainting ? 0 : displayedPaintContrastAmount,
            distortionAmount: isSimplePainting ? 0 : workspace.toolSession.brush.jitterAmount,
            alphaLockTexture: alphaLockTexture
        ) else {
            showStatus(.init(kind: .error, message: "无法生成填充，画布未改变"))
            return false
        }

        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        guard commandBuffer.status == .completed else { return false }
#if DEBUG
        guard !debugRejectsPixelEditCompletion else { return false }
#endif
        guard bootstrap.layerSurfaceStore.canPublish(stagedEdit),
              checkpointHistoryIfPossible(operationKind: historyOperationKind,
                  candidateChangedLayerIDs: [layerID], additionalOperationKinds: ["lassoFillRenderer"],
                  captureMode: .inPlaceChangedLayers([layerID]), pixelRegion: region),
              bootstrap.layerSurfaceStore.publish(stagedEdit) else { return false }
        bootstrap.layerSurfaceStore.compactTexture(for: surfaceID)

        thumbnails.invalidate(layerID)
        bootstrap.strokeEngine.resetBrushPipelineState()
        clearRecentBrushAdjustmentState()
        noteCanvasContentChanged(changedLayerIDs: [layerID])
        refresh(invalidatedLayerIDs: [layerID])
        recordDrawingActivityIfNeeded()
        showStatus(.init(kind: .success, message: successMessage))
        return true
    }

    @discardableResult
    func applyPixelOperation(
        to selectionShape: SelectionShape,
        operation: SelectionPixelOperation,
        historyOperationKind: String,
        successMessage: String,
        preservesExistingAlpha: Bool = false
    ) -> Bool {
        guard finishBrushWorkBeforePixelEdit(reason: "selectionPixelOperation") else { return false }
        let auditEnabled = PerformanceAuditStore.shared.isRecordingEnabled
        let totalStartNs = auditEnabled ? DispatchTime.now().uptimeNanoseconds : 0
        guard let layerID = bootstrap.interactionController.activeEditableLayerID() else {
            showStatus(.init(kind: .info, message: "当前图层已锁定"))
            return false
        }

        guard
            let surfaceID = bootstrap.layerSurfaceStore.surfaceID(for: layerID),
            let texture = bootstrap.layerSurfaceStore.readTexture(for: surfaceID)
        else {
            showStatus(.init(kind: .error, message: "无法访问当前图层"))
            return false
        }

        let clampedSelection = selectionShape.clamped(
            to: CanvasSize(width: texture.width, height: texture.height)
        )
        let minX = max(Int(clampedSelection.bounds.minX.rounded(.down)), 0)
        let minY = max(Int(clampedSelection.bounds.minY.rounded(.down)), 0)
        let maxX = min(Int(clampedSelection.bounds.maxX.rounded(.up)), texture.width)
        let maxY = min(Int(clampedSelection.bounds.maxY.rounded(.up)), texture.height)

        guard minX < maxX, minY < maxY else {
            showStatus(.init(kind: .info, message: "选区为空"))
            return false
        }

        let maskPreparationStartNs = auditEnabled ? DispatchTime.now().uptimeNanoseconds : 0
        let selectionMaskRegion = SelectionMaskRasterizer.selectionMaskRegion(
            for: clampedSelection,
            canvasSize: CanvasSize(width: texture.width, height: texture.height),
            originX: minX,
            originY: minY,
            width: maxX - minX,
            height: maxY - minY
        )
        if auditEnabled {
            let maskPreparationMs = Double(DispatchTime.now().uptimeNanoseconds - maskPreparationStartNs) / 1_000_000
            PerformanceAuditStore.shared.recordDuration("WorkspaceViewModel.applyPixelOperation.maskPreparation", ms: maskPreparationMs)
            PerformanceAuditStore.shared.recordDuration("WorkspaceViewModel.applyPixelOperation.snapshot", ms: 0)
        }

        // Keep the source immutable, including alpha-lock sampling, until the edit is accepted.
        let stagingStartNs = auditEnabled ? DispatchTime.now().uptimeNanoseconds : 0
        let region = PixelRegion(originX: minX, originY: minY, width: maxX - minX, height: maxY - minY)
        var allowsSparse = true
#if DEBUG
        guard !debugPreventsPixelEditPreparation else {
            showStatus(.init(kind: .error, message: "无法准备选区操作，画布未改变"))
            return false
        }
        allowsSparse = !debugUsesDenseSelectionStaging
#endif
        let workingBytes = texture.width * texture.height * (texture.pixelFormat == .rgba16Float ? 8 : 4)
        guard ensureDocumentResourceBudget(additionalWorkingBytes: workingBytes, action: "准备像素编辑") else { return false }
        let stagedEdit: StageOneLayerSurfaceStore.StagedPixelEdit
        do {
            stagedEdit = try bootstrap.layerSurfaceStore.preparePixelEdit(for: surfaceID, region: region, allowsSparse: allowsSparse)
        } catch {
            showStatus(.init(kind: .error, message: error.localizedDescription))
            return false
        }
        let resultTexture = stagedEdit.texture
        if auditEnabled {
            PerformanceAuditStore.shared.recordDuration("WorkspaceViewModel.applyPixelOperation.stagingCopy",
                ms: Double(DispatchTime.now().uptimeNanoseconds - stagingStartNs) / 1_000_000)
            PerformanceAuditStore.shared.recordInt("WorkspaceViewModel.applyPixelOperation.stagingBytes", value: stagedEdit.allocatedBytes)
        }
        let alphaLockTexture = (layerTransparentPixelLockEnabled(layerID) || preservesExistingAlpha) ? texture : nil

        let pixelOperationCaptureMode: HistoryCaptureMode
#if DEBUG
        pixelOperationCaptureMode = debugPixelOperationHistoryCaptureModeOverride ?? .inPlaceChangedLayers([layerID])
#else
        pixelOperationCaptureMode = .inPlaceChangedLayers([layerID])
#endif

        guard let commandBuffer = bootstrap.metalContext.commandQueue.makeCommandBuffer() else {
            showStatus(.init(kind: .error, message: "无法创建选区像素操作命令缓冲"))
            return false
        }

        let renderPassDescriptor = MTLRenderPassDescriptor()
        renderPassDescriptor.colorAttachments[0].texture = resultTexture
        renderPassDescriptor.colorAttachments[0].loadAction = .load
        renderPassDescriptor.colorAttachments[0].storeAction = .store

        let renderInput = renderInput(for: operation)
        let operationStartNs = auditEnabled ? DispatchTime.now().uptimeNanoseconds : 0
        guard bootstrap.selectionPixelOperationRenderer.encode(
            into: renderPassDescriptor,
            commandBuffer: commandBuffer,
            canvasSize: CanvasSize(width: texture.width, height: texture.height),
            selectionMaskOriginX: selectionMaskRegion.originX,
            selectionMaskOriginY: selectionMaskRegion.originY,
            selectionMaskWidth: selectionMaskRegion.width,
            selectionMaskHeight: selectionMaskRegion.height,
            selectionMaskAlphaBytes: selectionMaskRegion.alphaBytes,
            operationMode: renderInput.mode,
            premultipliedFillColor: renderInput.premultipliedColor,
            alphaLockTexture: alphaLockTexture
        ) else {
            showStatus(.init(kind: .error, message: "无法生成选区操作，画布未改变"))
            return false
        }

        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        guard commandBuffer.status == .completed else {
            showStatus(.init(kind: .error, message: "选区操作执行失败，画布未改变"))
            return false
        }
#if DEBUG
        guard !debugRejectsPixelEditCompletion else {
            showStatus(.init(kind: .error, message: "选区操作执行失败，画布未改变"))
            return false
        }
#endif

        if auditEnabled {
            let operationMs = Double(DispatchTime.now().uptimeNanoseconds - operationStartNs) / 1_000_000
            PerformanceAuditStore.shared.recordDuration("WorkspaceViewModel.applyPixelOperation.pixelMutation", ms: operationMs)
            PerformanceAuditStore.shared.recordDuration("WorkspaceViewModel.applyPixelOperation.restore", ms: 0)
        }

        guard bootstrap.layerSurfaceStore.canPublish(stagedEdit) else {
            showStatus(.init(kind: .error, message: "选区操作的源图层已改变，已取消提交"))
            return false
        }
        let historyCheckpointStartNs = auditEnabled ? DispatchTime.now().uptimeNanoseconds : 0
        guard checkpointHistoryIfPossible(
            operationKind: historyOperationKind,
            candidateChangedLayerIDs: [layerID],
            additionalOperationKinds: ["applyPixelOperation"],
            captureMode: pixelOperationCaptureMode,
            pixelRegion: PixelRegion(originX: minX, originY: minY, width: maxX - minX, height: maxY - minY)
        ) else { return false }
        if auditEnabled {
            let historyCheckpointMs = Double(DispatchTime.now().uptimeNanoseconds - historyCheckpointStartNs) / 1_000_000
            PerformanceAuditStore.shared.recordDuration("WorkspaceViewModel.applyPixelOperation.historyCheckpoint", ms: historyCheckpointMs)
        }

        // No suspension or live texture mutation occurs between the version check and publish.
        guard bootstrap.layerSurfaceStore.publish(stagedEdit) else {
            showStatus(.init(kind: .error, message: "选区操作的源图层已改变，未替换像素"))
            return false
        }
        bootstrap.layerSurfaceStore.compactTexture(for: surfaceID)
        thumbnails.invalidate(layerID)
        let uiConfirmStartNs = auditEnabled ? DispatchTime.now().uptimeNanoseconds : 0
        refresh(invalidatedLayerIDs: [layerID])
        noteCanvasContentChanged(changedLayerIDs: [layerID])
        recordDrawingActivityIfNeeded()
        showStatus(.init(kind: .success, message: successMessage))
        if auditEnabled {
            let uiConfirmMs = Double(DispatchTime.now().uptimeNanoseconds - uiConfirmStartNs) / 1_000_000
            PerformanceAuditStore.shared.recordDuration("WorkspaceViewModel.applyPixelOperation.uiConfirm", ms: uiConfirmMs)
            let totalMs = Double(DispatchTime.now().uptimeNanoseconds - totalStartNs) / 1_000_000
            PerformanceAuditStore.shared.recordDuration("WorkspaceViewModel.applyPixelOperation.total", ms: totalMs)
        }
        return true
    }
}
