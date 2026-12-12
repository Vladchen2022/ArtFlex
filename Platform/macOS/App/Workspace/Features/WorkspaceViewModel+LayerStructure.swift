import AppKit
@preconcurrency import Metal

extension WorkspaceViewModel {
    func prepareLayerDocument() throws -> LayerDocumentPreparation {
        guard !isWorkflowAdjustmentActive else { throw CanvasResourceError(message: "请先应用或取消当前调整") }
        try requireCommittedBrush(reason: "prepareLayerDocument")
        return try LayerDocumentPreparation(document: bootstrap.workspaceStore.state.document,
            source: bootstrap.layerSurfaceStore, metal: bootstrap.metalContext)
    }

    func publishLayerDocument(_ prepared: LayerDocumentPreparation) {
        bootstrap.workspaceStore.updateDocument { $0 = prepared.document }
        bootstrap.layerSurfaceStore.adoptContents(of: prepared.surfaces)
    }

    func addLayer() {
        guard ensureDocumentResourceBudget(additionalPaintLayers: 1, action: "新增图层") else { return }
        do {
            let prepared = try prepareLayerDocument()
            let id = try prepared.addLayer()
            guard checkpointHistoryIfPossible(operationKind: "layer.add", topologyOperation: true,
                captureMode: .topologyDelta(changedLayerIDs: [])) else { return }
            publishLayerDocument(prepared)
            refresh(); noteCanvasContentChanged()
            bootstrap.layerSurfaceStore.markKnownTransparent(for: id)
            showStatus(.init(kind: .success, message: "已新增图层"))
        } catch { showStatus(.init(kind: .error, message: error.localizedDescription)) }
    }

    func addCurveAdjustmentLayer() {
        guard !isSimplePainting else { return }
        guard ensureDocumentResourceBudget(
            additionalPaintLayers: 1,
            action: "新增调整层"
        ) else { return }
        guard checkpointHistoryIfPossible(
            operationKind: "layer.addCurveAdjustment",
            topologyOperation: true,
            captureMode: .topologyDelta(changedLayerIDs: [])
        ) else { return }
        var addedLayerID: LayerID?
        bootstrap.workspaceStore.updateDocument { document in
            addedLayerID = document.addCurveAdjustmentLayer().id
        }
        refresh()
        if let addedLayerID {
            bootstrap.layerSurfaceStore.markKnownTransparent(for: addedLayerID)
        }
        noteCanvasContentChanged(changedLayerIDs: [])
        showStatus(.init(kind: .success, message: "已新增非破坏式曲线调整层"))
    }

    var activeCurveAdjustmentLayerParameters: CurveAdjustmentParameters? {
        guard let layer = workspace.document.layer(workspace.document.activeLayerID),
              case .curves(let parameters)? = layer.adjustment else {
            return nil
        }
        return parameters
    }

    func setActiveCurveAdjustmentLayerChannel(_ channel: CurveChannel) {
        let layerID = workspace.document.activeLayerID
        bootstrap.workspaceStore.updateDocument { document in
            guard let index = document.layers.firstIndex(where: { $0.id == layerID }),
                  case .curves(var parameters)? = document.layers[index].adjustment else { return }
            parameters.selectedChannel = channel
            document.layers[index].adjustment = .curves(parameters)
        }
        hasUnsavedChanges = true
        refreshLightweight()
    }

    func updateActiveCurveAdjustmentLayer(
        _ state: CurveChannelState,
        channel: CurveChannel
    ) {
        let layerID = workspace.document.activeLayerID
        guard workspace.document.layer(layerID)?.isAdjustmentLayer == true else { return }
        guard beginAdjustmentLayerHistoryGestureIfNeeded(layerID: layerID) else { return }
        bootstrap.workspaceStore.updateDocument { document in
            guard let index = document.layers.firstIndex(where: { $0.id == layerID }),
                  case .curves(var parameters)? = document.layers[index].adjustment else { return }
            parameters.setState(state, for: channel)
            document.layers[index].adjustment = .curves(parameters)
        }
        refresh(invalidatedLayerIDs: [layerID])
        noteCanvasContentChanged(changedLayerIDs: [])
    }

    func resetActiveCurveAdjustmentLayer() {
        let layerID = workspace.document.activeLayerID
        guard let parameters = activeCurveAdjustmentLayerParameters,
              !parameters.isNeutral else { return }
        adjustmentLayerCheckpointResetTask?.cancel()
        adjustmentLayerCheckpointLayerID = nil
        guard checkpointHistoryIfPossible(
            operationKind: "layer.curveAdjustment.reset",
            candidateChangedLayerIDs: [layerID],
            captureMode: .inPlaceChangedLayers([layerID])
        ) else { return }
        bootstrap.workspaceStore.updateDocument { document in
            guard let index = document.layers.firstIndex(where: { $0.id == layerID }) else { return }
            document.layers[index].adjustment = .curves(.neutral)
        }
        refresh(invalidatedLayerIDs: [layerID])
        noteCanvasContentChanged(changedLayerIDs: [])
    }

    private func beginAdjustmentLayerHistoryGestureIfNeeded(layerID: LayerID) -> Bool {
        if adjustmentLayerCheckpointLayerID != layerID {
            guard checkpointHistoryIfPossible(
                operationKind: "layer.curveAdjustment.edit",
                candidateChangedLayerIDs: [layerID],
                captureMode: .inPlaceChangedLayers([layerID])
            ) else { return false }
            adjustmentLayerCheckpointLayerID = layerID
        }
        adjustmentLayerCheckpointResetTask?.cancel()
        adjustmentLayerCheckpointResetTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(650))
            guard !Task.isCancelled else { return }
            self?.adjustmentLayerCheckpointLayerID = nil
            self?.adjustmentLayerCheckpointResetTask = nil
        }
        return true
    }

    func addLayer(toGroup groupID: LayerID) {
        guard workspace.document.layer(groupID)?.isGroup == true else { return }
        guard ensureDocumentResourceBudget(
            additionalPaintLayers: 1,
            action: "新增图层"
        ) else { return }
        guard checkpointHistoryIfPossible(
            operationKind: "layer.addToGroup",
            topologyOperation: true,
            captureMode: .topologyDelta(changedLayerIDs: [])
        ) else { return }
        var addedLayerID: LayerID?
        bootstrap.workspaceStore.updateDocument { document in
            let layer = document.addLayer()
            addedLayerID = layer.id
            _ = document.setParent(Set([layer.id]), groupID: groupID)
        }
        refresh()
        if let addedLayerID {
            bootstrap.layerSurfaceStore.markKnownTransparent(for: addedLayerID)
            noteCanvasContentChanged(changedLayerIDs: [addedLayerID])
        }
        showStatus(.init(kind: .success, message: "已在图层组中新建图层"))
    }

    func addLayerGroup(containing layerIDs: Set<LayerID> = []) {
        guard !isSimplePainting else { return }
        guard checkpointHistoryIfPossible(
            operationKind: "layerGroup.add",
            topologyOperation: true,
            captureMode: .topologyDelta(changedLayerIDs: [])
        ) else { return }
        bootstrap.workspaceStore.updateDocument { document in
            _ = document.addGroup(named: "图层组", containing: layerIDs)
        }
        refresh()
        noteCanvasContentChanged(changedLayerIDs: [])
        showStatus(.init(kind: .success, message: "已新增图层组"))
    }

    func ungroupLayerGroup(_ groupID: LayerID) {
        guard workspace.document.layer(groupID)?.isGroup == true else { return }
        guard checkpointHistoryIfPossible(
            operationKind: "layerGroup.ungroup",
            topologyOperation: true,
            captureMode: .topologyDelta(changedLayerIDs: [])
        ) else { return }
        var changed = false
        bootstrap.workspaceStore.updateDocument { document in
            changed = document.removeGroupKeepingChildren(groupID)
        }
        refresh()
        if changed {
            noteCanvasContentChanged(changedLayerIDs: [])
            showStatus(.init(kind: .success, message: "已解散图层组"))
        }
    }

    func removeActiveLayer() {
        guard !isApplyingTransformCommit else {
            showStatus(.init(kind: .info, message: "正在应用变形，请稍候再删除图层"))
            return
        }

        if isTransformingSelection {
            cancelSelectionTransform(clearSelectionAfterCancel: true)
        }

        let removedLayerID = workspace.document.activeLayerID
        guard checkpointHistoryIfPossible(
            operationKind: "layer.delete",
            candidateChangedLayerIDs: [removedLayerID],
            topologyOperation: true,
            captureMode: .topologyDelta(changedLayerIDs: [removedLayerID])
        ) else { return }
        let initialCount = workspace.document.layers.count
        bootstrap.workspaceStore.updateDocument { document in
            document.removeActiveLayer()
        }
        refresh()

        if workspace.document.layers.count < initialCount {
            noteCanvasContentChanged()
            showStatus(.init(kind: .success, message: "已删除当前图层"))
        } else {
            showStatus(.init(kind: .info, message: "至少需要保留一个图层"))
        }
    }

    func duplicateActiveLayer() {
        guard ensureDocumentResourceBudget(additionalPaintLayers: 1,
            additionalMasks: workspace.document.layer(workspace.document.activeLayerID)?.mask == nil ? 0 : 1,
            action: "复制图层") else { return }
        do {
            let prepared = try prepareLayerDocument()
            _ = try prepared.duplicateActiveLayer()
            guard checkpointHistoryIfPossible(operationKind: "layer.duplicate", topologyOperation: true,
                captureMode: .topologyDelta(changedLayerIDs: [])) else { return }
            publishLayerDocument(prepared)
            refresh(); noteCanvasContentChanged()
            showStatus(.init(kind: .success, message: "已复制图层"))
        } catch { showStatus(.init(kind: .error, message: error.localizedDescription)) }
    }

    func mergeActiveLayerDown() {
        guard !isTransformingSelection else {
            showStatus(.init(kind: .info, message: "请先应用或取消变形"))
            return
        }

        guard let context = workspace.document.activeMergeDownContext else {
            showStatus(.init(kind: .info, message: "没有可向下合并的图层"))
            return
        }

        guard !workspace.document.isLayerEffectivelyLocked(context.source.id),
              !workspace.document.isLayerEffectivelyLocked(context.destination.id) else {
            showStatus(.init(kind: .info, message: "锁定图层无法合并"))
            return
        }
        guard !context.destination.isAdjustmentLayer else {
            showStatus(.init(kind: .info, message: "绘画图层不能直接向下合并到调整层；请先合并调整层"))
            return
        }

        do {
            let prepared = try prepareLayerDocument()
            let plan = try LayerMergeDownPlan(document: prepared.document, context: context)
            guard prepared.document.completeMergeDown(
                using: context,
                mergedVisibility: context.source.isVisible || context.destination.isVisible,
                bakedGroupOpacities: plan.bakedGroupOpacities
            ) else { return }
            guard try commitLayerMerge(prepared, documentToComposite: plan.documentToComposite,
                                       layers: [context.destination, context.source], target: context.destination.id,
                                       operationKind: "layer.mergeDown") else { return }
            let message = plan.bakedGroupOpacities == nil ? "已向下合并图层" : "已向下合并图层，保留合并时的组透明效果"
            showStatus(.init(kind: .success, message: message))
        } catch {
            showStatus(.init(kind: .error, message: error.localizedDescription))
        }
    }

    func mergeVisibleLayers() {
        guard !isTransformingSelection else {
            showStatus(.init(kind: .info, message: "请先应用或取消变形"))
            return
        }

        guard let context = workspace.document.mergeVisibleContext else {
            showStatus(.init(kind: .info, message: "至少需要两个可见图层"))
            return
        }

        let layerStates = workspace.document.effectiveLayerStates()
        guard context.visibleLayers.allSatisfy({ layerStates[$0.id]?.isLocked == false }) else {
            showStatus(.init(kind: .info, message: "锁定图层无法合并"))
            return
        }

        do {
            let prepared = try prepareLayerDocument()
            let documentToComposite = prepared.document
            guard prepared.document.completeMergeVisible(using: context, mergedVisibility: true) else { return }
            guard try commitLayerMerge(prepared, documentToComposite: documentToComposite, layers: context.visibleLayers,
                                       target: context.target.id, operationKind: "layer.mergeVisible") else { return }
            showStatus(.init(kind: .success, message: "已合并可见图层"))
        } catch {
            showStatus(.init(kind: .error, message: error.localizedDescription))
        }
    }

    private func commitLayerMerge(
        _ prepared: LayerDocumentPreparation,
        documentToComposite: ArtDocument,
        layers: [LayerRecord],
        target: LayerID,
        operationKind: String
    ) throws -> Bool {
        guard let targetIndex = prepared.document.layers.firstIndex(where: { $0.id == target }),
              let targetSurfaceID = prepared.surfaces.surfaceID(for: target) else {
            throw CanvasResourceError(message: "无法访问合并纹理")
        }

        prepared.document.cropRetention = try RetainedCropLayerOperations.merged(
            document: documentToComposite, layers: layers, target: target, metal: bootstrap.metalContext,
            serializer: bootstrap.textureSerializer, merger: bootstrap.layerMergeController
        )
        let composite = try composites.makeCompositeTexture(layers: layers, document: documentToComposite, waitUntilCompleted: true)
        prepared.document.layers[targetIndex].mask = nil
        prepared.document.layers[targetIndex].adjustment = nil
        prepared.surfaces.swapTexture(for: targetSurfaceID, with: composite)
        prepared.surfaces.removeMaskTexture(for: target)

        let mergedLayerIDs = layers.map(\.id)
        guard checkpointHistoryIfPossible(
            operationKind: operationKind, candidateChangedLayerIDs: mergedLayerIDs,
            topologyOperation: true, captureMode: .topologyDelta(changedLayerIDs: mergedLayerIDs)
        ) else { return false }

        publishLayerDocument(prepared)
        refresh()
        noteCanvasContentChanged()
        return true
    }

    func stampVisibleLayers() {
        guard !isSimplePainting else { return }
        guard !isTransformingSelection else {
            showStatus(.init(kind: .info, message: "请先应用或取消变形"))
            return
        }

        guard flushBrushEditingBoundary(reason: "stampVisibleLayers") else { return }
        let visible = VisibleLayerStack(workspace.document)
        guard visible.layers.contains(where: { (visible.states[$0.id]?.opacity ?? 0) > 0 }) else {
            showStatus(.init(kind: .info, message: "当前没有可盖印的可见图层"))
            return
        }
        guard ensureDocumentResourceBudget(
            additionalPaintLayers: 1,
            action: "盖印可见图层"
        ) else { return }

        do {
            let stampedTexture = try makeVisibleCompositeTexture()
            let prepared = try prepareLayerDocument()
            let createdLayerID = try prepared.addLayer(named: "盖印图层")
            guard let surfaceID = prepared.surfaces.surfaceID(for: createdLayerID) else { throw CocoaError(.fileWriteUnknown) }
            prepared.surfaces.swapTexture(for: surfaceID, with: stampedTexture)
            guard checkpointHistoryIfPossible(operationKind: "layer.stampVisible", topologyOperation: true,
                additionalOperationKinds: ["layer.composite"], captureMode: .topologyDelta(changedLayerIDs: [])) else { return }
            publishLayerDocument(prepared)
            refresh(invalidatedLayerIDs: [createdLayerID])
            noteCanvasContentChanged(changedLayerIDs: [createdLayerID])
            recordDrawingActivityIfNeeded()
            showStatus(.init(kind: .success, message: "已盖印所有可见图层"))
        } catch {
            showStatus(.init(kind: .error, message: error.localizedDescription))
        }
    }
}
