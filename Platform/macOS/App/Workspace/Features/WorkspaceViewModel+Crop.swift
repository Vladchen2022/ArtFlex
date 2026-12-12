import AppKit
@preconcurrency import Metal

extension WorkspaceViewModel {
    var canvasCropState: CanvasCropInteractionState {
        get { editingSessions.canvasCropState }
        set { editingSessions.canvasCropState = newValue }
    }

    func beginCanvasCrop(at point: CanvasPoint, handleRadius: Double) {
        guard workspace.toolSession.activeTool == .canvasCrop else { return }
        canvasCropState.begin(
            at: point,
            canvasSize: workspace.document.canvasSize,
            handleRadius: handleRadius
        )
    }

    func updateCanvasCrop(to point: CanvasPoint) {
        guard workspace.toolSession.activeTool == .canvasCrop else { return }
        canvasCropState.update(to: point, canvasSize: workspace.document.canvasSize)
    }

    func endCanvasCrop(at point: CanvasPoint) {
        guard workspace.toolSession.activeTool == .canvasCrop else { return }
        canvasCropState.end(at: point, canvasSize: workspace.document.canvasSize)
    }

    func cancelCanvasCrop() {
        cancelDocumentPreparation()
        guard canvasCropState.bounds != nil || canvasCropState.isDragging else { return }
        canvasCropState.cancel()
        showStatus(.init(kind: .info, message: "已取消画布裁剪"))
    }

    func applyCanvasCrop() {
        guard !isPreparingDocumentEdit else { return }
        guard workspace.toolSession.activeTool == .canvasCrop else { return }
        guard let cropBounds = canvasCropState.pixelBounds(in: workspace.document.canvasSize) else {
            showStatus(.init(kind: .info, message: "请先拖出裁剪区域"))
            return
        }
        let sourceX = Int(cropBounds.minX), sourceY = Int(cropBounds.minY)
        let targetSize = CanvasSize(width: Int(cropBounds.size.x), height: Int(cropBounds.size.y))
        guard targetSize.width > 0, targetSize.height > 0 else { return }
        guard sourceX != 0 || sourceY != 0 || targetSize != workspace.document.canvasSize else {
            showStatus(.init(kind: .info, message: "裁剪区域与当前画布相同"))
            return
        }
        _ = flushBrushEditingBoundary(reason: "canvasCrop")
        guard !bootstrap.strokeEngine.hasPendingBrushWork,
              !bootstrap.strokeEngine.hasPendingBrushCommitJobs else {
            showStatus(.init(kind: .error, message: "仍有笔触未完成，暂不能裁剪"))
            return
        }
        guard ensureDocumentResourceBudget(
            additionalWorkingBytes: targetSize.width * targetSize.height
                * (workspace.document.paintLayers.count * workspace.document.colorStandard.pixelFormat.encoding.bytesPerPixel
                   + workspace.document.paintLayers.filter { $0.mask != nil }.count),
            action: "裁剪画布"
        ) else { return }
        let document = workspace.document
        let shouldRelay = !isApplyingMirroredIdeationOperation
        let frozen = WorkspaceUncheckedBox(bootstrap.layerSurfaceStore.sharedCopy())
        let services = WorkspaceUncheckedBox((bootstrap.metalContext, bootstrap.textureSerializer))
        let layerIDs = document.paintLayers.map(\.id)
        let workingBytes = document.canvasSize.width * document.canvasSize.height
            * (document.paintLayers.count * document.colorStandard.pixelFormat.encoding.bytesPerPixel
               + document.paintLayers.filter { $0.mask != nil }.count) * 3
        prepareDocumentEdit(workingBytes: workingBytes, message: "正在准备裁剪，可按 Esc 取消") { cancellation in
            let prepared = try NonDestructiveCanvasCrop.prepare(document: document, source: frozen.value,
                region: .init(originX: sourceX, originY: sourceY, width: targetSize.width, height: targetSize.height),
                metal: services.value.0, serializer: services.value.1, cancellation: cancellation)
            var snapshots: [LayerHistorySnapshot] = []
            for layer in document.paintLayers {
                for kind in (layer.mask == nil ? [LayerHistoryResourceKind.content] : [.content, .mask]) {
                    try cancellation.check()
                    let read = try frozen.value.freezeRead(for: .init(layerID: layer.id, kind: kind))
                    snapshots.append(.init(layerID: layer.id, resourceKind: kind,
                        texture: try services.value.1.snapshot(texture: read.texture)))
                }
            }
            return WorkspaceUncheckedBox((prepared, snapshots))
        } publish: { [weak self] result in
            guard let self, self.canvasCropState.pixelBounds(in: document.canvasSize) == cropBounds else { return }
            let (prepared, snapshots) = result.value
            self.publishCanvasCrop(prepared, snapshots: snapshots, cropBounds: cropBounds,
                sourceX: sourceX, sourceY: sourceY, targetSize: targetSize, layerIDs: layerIDs, shouldRelay: shouldRelay)
        }
    }

    private func publishCanvasCrop(_ prepared: NonDestructiveCanvasCrop.Result, snapshots: [LayerHistorySnapshot],
                                  cropBounds: CanvasRect, sourceX: Int, sourceY: Int,
                                  targetSize: CanvasSize, layerIDs: [LayerID], shouldRelay: Bool) {
            guard checkpointHistoryIfPossible(operationKind: "canvas.crop", candidateChangedLayerIDs: layerIDs,
                topologyOperation: true, captureMode: .full, preparedSnapshots: snapshots) else { return }
            ideationBranchActivityHandler?()
            bootstrap.workspaceStore.updateDocument { document in
                document.perspectiveGuide = document.perspectiveGuide?.cropped(originX: sourceX, originY: sourceY)
                document.canvasSize = targetSize
                document.cropRetention = prepared.retention
                for index in document.layers.indices {
                    document.layers[index].editableContent?.crop(originX: sourceX, originY: sourceY)
                }
            }
            bootstrap.workspaceStore.updateSelection { $0 = .empty }
            bootstrap.workspaceStore.updateViewport { $0 = .stageOneDefault }
            bootstrap.layerSurfaceStore.adoptContents(of: prepared.surfaces)
            canvasCropState.cancel()
            bootstrap.strokeEngine.resetBrushPipelineState()
            clearRecentBrushAdjustmentState()
            invalidateWholeLayerInteractionBoundsCache()
            refresh()
            noteCanvasContentChanged(changedLayerIDs: Set(layerIDs))
            if shouldRelay { relayIdeationOperation(.applyCanvasCrop(cropBounds)) }
            showStatus(.init(kind: .success, message: "已调整画布为 \(targetSize.width) × \(targetSize.height)，框外像素已保留，可重新展开"))
    }

    func expandRetainedCanvas() {
        guard let bounds = workspace.document.cropRetention?.fullBounds else { return }
        canvasCropState.bounds = .init(origin: .init(x: Double(bounds.originX), y: Double(bounds.originY)),
                                      size: .init(x: Double(bounds.width), y: Double(bounds.height)))
        applyCanvasCrop()
    }
}
