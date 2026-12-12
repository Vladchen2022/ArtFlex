import AppKit
@preconcurrency import Metal

extension WorkspaceViewModel {
    var activeMaskEditingLayerID: LayerID? {
        get { editingSessions.activeMaskEditingLayerID }
        set { editingSessions.activeMaskEditingLayerID = newValue }
    }

    func selectLayer(_ layerID: LayerID) {
        if layerID != workspace.document.activeLayerID, deferSwitchUntilTransformApplies(.layer(layerID)) { return }
        cancelSelectionRefinementPreview()
        finishRecentTextureAdjustment(apply: false)
        paintingBlocker = nil
        if layerID != workspace.document.activeLayerID {
            if isApplyingGradientCommit || gradientSession.shouldApplyBeforeLeaving(workspace.toolSession.activeTool) {
                deferredGradientAction = .layerSwitch(layerID)
                if !isApplyingGradientCommit { applyActiveGradientSession() }
                return
            }
            if gradientSession.hasDraft { gradientSession.cancel() }
        }
        if straightLineState.phase == .pending,
           !commitPendingStraightLine() {
            return
        }
        guard flushBrushEditingBoundary(reason: "selectLayer") else { return }
        adjustmentLayerCheckpointResetTask?.cancel()
        adjustmentLayerCheckpointResetTask = nil
        adjustmentLayerCheckpointLayerID = nil
        if workspace.document.activeLayerID != layerID {
            activeMaskEditingLayerID = nil
            lastLayerMaskStrokeSample = nil
            maskStrokeHistoryAccepted = false
            guard resolveColorAdjustmentSessionIfNeeded(reason: .layerChange) else { return }
            guard resolveCurveAdjustmentSessionIfNeeded(reason: .layerChange) else { return }
            resolveTransformSession(reason: .layerChange)
            if workspace.toolSession.activeTool == .textureFill {
                resetTextureFillGesture(reason: "layerChange")
            }
        }
        bootstrap.workspaceStore.updateDocument { document in
            document.setActiveLayer(layerID)
        }
        refreshLightweight()
    }

    func addMaskToActiveLayer(revealsAll: Bool = true) {
        guard !isSimplePainting else { return }
        let layerID = workspace.document.activeLayerID
        guard workspace.document.layer(layerID)?.isPaintLayer == true else {
            showStatus(.init(kind: .info, message: "只有绘画图层可以添加蒙版"))
            return
        }
        guard workspace.document.layer(layerID)?.mask == nil else {
            beginEditingActiveLayerMask()
            return
        }
        guard ensureDocumentResourceBudget(
            additionalMasks: 1,
            action: "添加图层蒙版"
        ) else { return }
        do {
            let prepared = try prepareLayerDocument()
            try prepared.addMask(to: layerID, revealsAll: revealsAll)
            guard checkpointHistoryIfPossible(operationKind: "layerMask.add", candidateChangedLayerIDs: [layerID],
                topologyOperation: true, captureMode: .topologyDelta(changedLayerIDs: [layerID])) else { return }
            publishLayerDocument(prepared)
        } catch { showStatus(.init(kind: .error, message: error.localizedDescription)); return }
        activeMaskEditingLayerID = layerID
        selectTool(.brush)
        noteCanvasContentChanged(changedLayerIDs: [layerID])
        refresh(invalidatedLayerIDs: [layerID])
        showStatus(.init(kind: .success, message: revealsAll ? "已添加显示全部蒙版" : "已添加隐藏全部蒙版"))
    }

    func beginEditingActiveLayerMask() {
        guard !isSimplePainting else { return }
        let layerID = workspace.document.activeLayerID
        guard workspace.document.layer(layerID)?.mask != nil else {
            showStatus(.init(kind: .info, message: "当前图层没有蒙版"))
            return
        }
        activeMaskEditingLayerID = layerID
        selectTool(.brush)
        showStatus(.init(kind: .info, message: "正在编辑图层蒙版：白色显示，黑色隐藏，灰色部分显示；橡皮擦隐藏"))
    }

    func stopEditingLayerMask() {
        maskStrokeHistoryAccepted = false
        activeMaskEditingLayerID = nil
        lastLayerMaskStrokeSample = nil
        showStatus(.init(kind: .info, message: "已返回图层内容编辑"))
    }

    func toggleActiveLayerMaskEnabled() {
        let layerID = workspace.document.activeLayerID
        guard let mask = workspace.document.layer(layerID)?.mask else { return }
        guard checkpointHistoryIfPossible(
            operationKind: "layerMask.toggle",
            candidateChangedLayerIDs: [],
            captureMode: .metadataOnly
        ) else { return }
        bootstrap.workspaceStore.updateDocument { document in
            guard let index = document.layers.firstIndex(where: { $0.id == layerID }) else { return }
            document.layers[index].mask?.isEnabled = !mask.isEnabled
        }
        noteCanvasContentChanged(changedLayerIDs: [])
        refreshLightweight()
    }

    func invertActiveLayerMask() {
        let layerID = workspace.document.activeLayerID
        guard workspace.document.layer(layerID)?.mask != nil,
              flushBrushEditingBoundary(reason: "layerMask.invert"),
              let texture = bootstrap.layerSurfaceStore.readMaskTexture(for: layerID) else { return }
        do {
            let retained = try RetainedCropLayerOperations.mask(document: workspace.document, layerID: layerID)
            var inverted = try bootstrap.textureSerializer.snapshot(texture: texture)
            inverted.pixelData.withUnsafeMutableBytes { buffer in
                for i in buffer.indices { buffer[i] = ~buffer[i] }
            }
            let prepared = try bootstrap.layerSurfaceStore.prepareSnapshotResource(inverted, metal: bootstrap.metalContext)
            try bootstrap.textureSerializer.restore(snapshot: inverted, into: prepared.texture)
            guard checkpointHistoryIfPossible(operationKind: "layerMask.invert", candidateChangedLayerIDs: [layerID],
                captureMode: .inPlaceChangedLayers([layerID])) else { return }
            bootstrap.layerSurfaceStore.installFrozenResource(prepared, for: .init(layerID: layerID, kind: .mask))
            bootstrap.workspaceStore.updateDocument { $0.cropRetention = retained }
            noteCanvasContentChanged(changedLayerIDs: [layerID])
            refresh(invalidatedLayerIDs: [layerID])
            showStatus(.init(kind: .success, message: "已反相图层蒙版"))
        } catch {
            showStatus(.init(kind: .error, message: error.localizedDescription))
        }
    }

    func deleteActiveLayerMask() {
        let layerID = workspace.document.activeLayerID
        guard workspace.document.layer(layerID)?.mask != nil else { return }
        guard checkpointHistoryIfPossible(
            operationKind: "layerMask.delete",
            candidateChangedLayerIDs: [layerID],
            topologyOperation: true,
            captureMode: .topologyDelta(changedLayerIDs: [layerID])
        ) else { return }
        bootstrap.workspaceStore.updateDocument { document in
            guard let index = document.layers.firstIndex(where: { $0.id == layerID }) else { return }
            document.layers[index].mask = nil
            document.cropRetention?.tiles.removeAll { $0.key == LayerResourceKey(layerID: layerID, kind: .mask) }
        }
        bootstrap.layerSurfaceStore.removeMaskTexture(for: layerID)
        activeMaskEditingLayerID = nil
        lastLayerMaskStrokeSample = nil
        noteCanvasContentChanged(changedLayerIDs: [layerID])
        refresh(invalidatedLayerIDs: [layerID])
        showStatus(.init(kind: .success, message: "已删除图层蒙版"))
    }

    func setLayerBlendMode(_ layerID: LayerID, blendMode: LayerBlendMode) {
        guard !isSimplePainting else { return }
        guard workspace.document.layer(layerID)?.blendMode != blendMode else { return }
        guard checkpointHistoryIfPossible(captureMode: .metadataOnly) else { return }
        bootstrap.workspaceStore.updateDocument { document in
            document.setLayerBlendMode(layerID, blendMode: blendMode)
        }
        refreshLightweight()
        noteCanvasContentChanged(changedLayerIDs: [])
    }

    func toggleLayerClipping(_ layerID: LayerID) {
        guard !isSimplePainting,
              commitLayerMetadataChange(unchangedMessage: "当前图层下方没有可用的剪贴目标", {
                  $0.toggleLayerClipping(layerID)
              }) else { return }
        let enabled = workspace.document.layer(layerID)?.clipTargetLayerID != nil
        showStatus(.init(kind: .info, message: enabled ? "已创建剪贴图层" : "已解除剪贴图层"))
    }

    func toggleLayerReference(_ layerID: LayerID) {
        guard checkpointHistoryIfPossible(captureMode: .metadataOnly) else { return }
        bootstrap.workspaceStore.updateDocument { document in
            document.toggleLayerReference(layerID)
        }
        refreshLightweight()
        let enabled = workspace.document.layer(layerID)?.isReference == true
        showStatus(.init(kind: .info, message: enabled ? "已设为填充参考图层" : "已取消填充参考图层"))
    }

    func moveLayers(_ layerIDs: Set<LayerID>, toGroup groupID: LayerID?) {
        guard commitLayerMetadataChange({ $0.setParent(layerIDs, groupID: groupID) }) else { return }
        showStatus(.init(kind: .success, message: groupID == nil ? "已移出图层组" : "已移入图层组"))
    }

    func setLayerVisibility(_ layerID: LayerID, isVisible: Bool) {
        guard checkpointHistoryIfPossible(captureMode: .metadataOnly) else { return }
        bootstrap.workspaceStore.updateDocument { document in
            document.setLayerVisibility(layerID, isVisible: isVisible)
        }
        refreshLightweight()
        noteCanvasContentChanged(changedLayerIDs: [])
    }

    func toggleLayerLock(_ layerID: LayerID) {
        guard checkpointHistoryIfPossible(captureMode: .metadataOnly) else { return }
        bootstrap.workspaceStore.updateDocument { document in
            document.toggleLayerLock(layerID)
        }
        let updatedDocument = bootstrap.workspaceStore.state.document
        if workspace.toolSession.activeTool == .textureFill,
           updatedDocument.activeLayerID == layerID,
           updatedDocument.layers.first(where: { $0.id == layerID })?.isLocked == true {
            resetTextureFillGesture(reason: "layerLock")
        }
        refreshLightweight()
    }

    func toggleLayerTransparentPixelLock(_ layerID: LayerID) {
        guard checkpointHistoryIfPossible(captureMode: .metadataOnly) else { return }
        bootstrap.workspaceStore.updateDocument { document in
            document.toggleLayerTransparentPixelLock(layerID)
        }
        let updatedDocument = bootstrap.workspaceStore.state.document
        refreshLightweight()
        let isEnabled = updatedDocument.layers.first(where: { $0.id == layerID })?.locksTransparentPixels == true
        showStatus(.init(kind: .info, message: isEnabled ? "已锁定透明像素" : "已解除锁定透明像素"))
    }

    func layerTransparentPixelLockEnabled(_ layerID: LayerID) -> Bool {
        workspace.document.layers.first(where: { $0.id == layerID })?.locksTransparentPixels == true
    }

    func setActiveLayerOpacity(_ opacity: Float) {
        setLayerOpacity(opacity, for: workspace.document.activeLayerID)
    }

    func setLayerOpacity(_ opacity: Float, for layerID: LayerID) {
        guard opacity.isFinite else { return }
        let opacity = min(max(opacity, 0), 1)
        guard let current = workspace.document.layer(layerID)?.opacity, abs(current - opacity) > 0.0001 else { return }
        if let editingID = layerOpacityEdit?.layerID, editingID != layerID {
            endLayerOpacityChange(editingID)
        }
        guard flushBrushEditingBoundary(reason: "setLayerOpacity") else { return }
        if layerOpacityEdit?.didMutate != true {
            guard checkpointHistoryIfPossible(captureMode: .metadataOnly) else { return }
        }
        bootstrap.workspaceStore.updateDocument { document in
            document.setLayerOpacity(layerID, opacity: opacity)
        }
        refreshLightweight()
        if layerOpacityEdit != nil {
            layerOpacityEdit?.didMutate = true
        } else {
            noteCanvasContentChanged(changedLayerIDs: [])
        }
    }

    func beginActiveLayerOpacityChange() {
        beginLayerOpacityChange(workspace.document.activeLayerID)
    }

    func endActiveLayerOpacityChange() {
        endLayerOpacityChange()
    }

    func beginLayerOpacityChange(_ layerID: LayerID) {
        guard layerOpacityEdit?.layerID != layerID else { return }
        endLayerOpacityChange()
        layerOpacityEdit = (layerID, false)
    }

    func endLayerOpacityChange(_ layerID: LayerID? = nil) {
        guard let edit = layerOpacityEdit, layerID == nil || edit.layerID == layerID else { return }
        layerOpacityEdit = nil
        if edit.didMutate {
            noteCanvasContentChanged(changedLayerIDs: [])
        }
    }

    private func commitLayerMetadataChange(
        unchangedMessage: String? = nil,
        _ change: (inout ArtDocument) -> Bool
    ) -> Bool {
        guard flushBrushEditingBoundary(reason: "commitLayerMetadataChange") else { return false }
        var candidate = bootstrap.workspaceStore.state.document
        guard change(&candidate) else {
            if let unchangedMessage { showStatus(.init(kind: .info, message: unchangedMessage)) }
            return false
        }
        guard checkpointHistoryIfPossible(captureMode: .metadataOnly) else { return false }
        bootstrap.workspaceStore.updateDocument { $0 = candidate }
        refreshLightweight()
        noteCanvasContentChanged(changedLayerIDs: [])
        return true
    }

    func moveActiveLayerUp() {
        guard commitLayerMetadataChange(unchangedMessage: "图层已经在最上方", {
            $0.moveActiveLayerUp()
        }) else { return }
        showStatus(.init(kind: .info, message: "已上移图层"))
    }

    func moveActiveLayerDown() {
        guard commitLayerMetadataChange(unchangedMessage: "图层已经在最下方", {
            $0.moveActiveLayerDown()
        }) else { return }
        showStatus(.init(kind: .info, message: "已下移图层"))
    }

    func moveLayer(_ layerID: LayerID, toDisplayIndex displayIndex: Int) {
        guard commitLayerMetadataChange({ document in
            let topIndex = max(0, document.layers.count - 1)
            let target = topIndex - min(max(displayIndex, 0), topIndex)
            return document.moveLayer(layerID, toIndex: target)
        }) else { return }
        showStatus(.init(kind: .success, message: "已调整图层顺序"))
    }

    func moveLayer(_ layerID: LayerID, toDisplayInsertionIndex insertionIndex: Int) {
        guard commitLayerMetadataChange({ $0.moveLayer(layerID, toDisplayInsertionIndex: insertionIndex) }) else { return }
        showStatus(.init(kind: .success, message: "已调整图层顺序"))
    }

    func renameLayer(_ layerID: LayerID, to name: String) {
        guard commitLayerMetadataChange({ $0.renameLayer(layerID, to: name) }) else { return }
        showStatus(.init(kind: .success, message: "已重命名图层"))
    }

    func canvasLayerPickCandidates(at point: CanvasPoint, requestID: UUID) async throws -> [CanvasLayerPickCandidate] {
        guard isSessionActive, !hasModalEditSession, !isWorkflowAdjustmentActive,
              documentPersistenceBlockReason(action: "查找图层") == nil,
              (!hasPendingBrushEdits || flushBrushEditingBoundary(reason: "layer.pick")) else {
            throw CanvasResourceError(message: "请先完成或取消当前编辑，再查找图层")
        }
        let context = WorkspaceEditingSessions.LayerPickContext(id: requestID,
            document: workspace.document, contentRevision: canvasContentRevision)
        editingSessions.layerPickContext = context
        let pending = try canvasLayerPicker.enqueue(at: point, document: context.document,
            surfaces: bootstrap.layerSurfaceStore, serializer: bootstrap.textureSerializer)
        let candidates = try await Task.detached(priority: .userInitiated) { try pending.read() }.value
        guard !Task.isCancelled, isCanvasLayerPickCurrent(requestID) else { throw CancellationError() }
        return candidates
    }

    func canvasLayerPickPreview(_ layerID: LayerID, requestID: UUID) async throws -> CGImage? {
        guard isCanvasLayerPickCurrent(requestID) else { throw CancellationError() }
        let pending = try canvasLayerPicker.enqueuePreview(layerID: layerID, document: workspace.document,
            surfaces: bootstrap.layerSurfaceStore, serializer: bootstrap.textureSerializer, metal: bootstrap.metalContext)
        let image = try await Task.detached(priority: .utility) {
            guard let snapshot = try pending.read().first else { return nil as CGImage? }
            return SnapshotPreview.snapshotImage(from: snapshot, maxDimension: 256, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        }.value
        guard !Task.isCancelled, isCanvasLayerPickCurrent(requestID) else { throw CancellationError() }
        return image
    }

    private func isCanvasLayerPickCurrent(_ requestID: UUID) -> Bool {
        guard let context = editingSessions.layerPickContext else { return false }
        return isSessionActive && context.id == requestID && context.document == workspace.document
            && context.contentRevision == canvasContentRevision && !hasModalEditSession && !isWorkflowAdjustmentActive
    }

    @discardableResult func selectCanvasPickedLayer(_ layerID: LayerID, requestID: UUID) -> Bool {
        guard isCanvasLayerPickCurrent(requestID), workspace.document.layer(layerID)?.isPaintLayer == true,
              workspace.document.isLayerEffectivelyVisible(layerID) else { return false }
        selectLayerContent(layerID)
        editingSessions.layerPickContext = nil
        return workspace.document.activeLayerID == layerID
    }

    func cancelCanvasLayerPick(_ requestID: UUID) {
        if editingSessions.layerPickContext?.id == requestID { editingSessions.layerPickContext = nil }
    }

    func loadLayerThumbnail(for layerID: LayerID, maxDimension: Int = 40) async -> CGImage? {
        await thumbnails.image(for: layerID, in: workspace.document, maxDimension: maxDimension)
    }
}

extension WorkspaceViewModel {
    var editingTargetTitle: String {
        let layer = workspace.document.layer(workspace.document.activeLayerID)
        let target = activeMaskEditingLayerID == layer?.id ? "蒙版" : "图层内容"
        return "\(layer?.name ?? "未选择图层") · \(target)" + (workspace.selection.committedShape == nil ? "" : " · 选区内")
    }

    @discardableResult
    func checkPaintingTarget() -> Bool {
        guard let layer = workspace.document.layer(workspace.document.activeLayerID) else { return false }
        var current: LayerRecord? = layer
        var visited: Set<LayerID> = []
        while let item = current, visited.insert(item.id).inserted {
            if item.isLocked {
                paintingBlocker = .init(message: "“\(item.name)”已锁定", action: .unlock, layerID: item.id)
                return false
            }
            if !item.isVisible {
                paintingBlocker = .init(message: "“\(item.name)”已隐藏", action: .show, layerID: item.id)
                return false
            }
            current = item.parentID.flatMap { workspace.document.layer($0) }
        }
        if layer.isAdjustmentLayer && activeMaskEditingLayerID != layer.id {
            paintingBlocker = .init(message: "调整层不能直接绘画", action: .newLayer)
            return false
        }
        if layer.editableContent != nil && activeMaskEditingLayerID != layer.id {
            paintingBlocker = .init(message: "可编辑图层需先栅格化，或新建绘画层", action: .rasterize, layerID: layer.id)
            return false
        }
        paintingBlocker = nil
        return true
    }

    func resolvePaintingBlocker() {
        guard let blocker = paintingBlocker else { return }
        switch blocker.action {
        case .unlock:
            if let id = blocker.layerID, workspace.document.layer(id)?.isLocked == true { toggleLayerLock(id) }
        case .show:
            if let id = blocker.layerID { setLayerVisibility(id, isVisible: true) }
        case .newLayer: addLayer()
        case .rasterize: if let id = blocker.layerID { rasterizeEditableLayer(id) }
        }
        _ = checkPaintingTarget()
    }

    func selectLayerContent(_ id: LayerID) {
        selectLayer(id)
        if workspace.document.activeLayerID == id { stopEditingLayerMask() }
    }

    func selectLayerMask(_ id: LayerID) {
        selectLayer(id)
        if workspace.document.activeLayerID == id { beginEditingActiveLayerMask() }
    }

    func maskThumbnailKey(for id: LayerID) -> MaskThumbnailKey? {
        guard let texture = bootstrap.layerSurfaceStore.readMaskTexture(for: id) else { return nil }
        let cursor = bootstrap.layerSurfaceStore.changeJournal(for: .init(layerID: id, kind: .mask)).cursor
        return .init(layerID: id, epoch: cursor.epoch, revision: cursor.revision, textureID: ObjectIdentifier(texture))
    }

    func loadMaskThumbnail(for id: LayerID) async -> CGImage? {
        guard let key = maskThumbnailKey(for: id),
              let texture = bootstrap.layerSurfaceStore.readMaskTexture(for: id) else { return nil }
        let box = WorkspaceUncheckedBox(texture), token = WorkCancellation()
        let serializer = WorkspaceUncheckedBox(bootstrap.textureSerializer)
        let image = await withTaskCancellationHandler {
            await maskThumbnailStore.image(key: key, cancellation: token) {
                guard let snapshot = try? serializer.value.downsampledSnapshot(texture: box.value,
                    divisor: max(1, (max(box.value.width, box.value.height) + 47) / 48)) else { return nil }
                return SnapshotPreview.snapshotImage(from: snapshot, maxDimension: 40)
            }
        } onCancel: { token.cancel() }
        guard key == maskThumbnailKey(for: id), !Task.isCancelled else { return nil }
        return image
    }
}
