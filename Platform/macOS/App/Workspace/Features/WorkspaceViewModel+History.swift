import ArtFlexPolicies
import ArtFlexLifecycle
import AppKit
@preconcurrency import Metal

extension WorkspaceViewModel {
    var editableLayerDraft: EditableLayerDraft? {
        get { editingSessions.editableLayerDraft }
        set { editingSessions.editableLayerDraft = newValue }
    }

    func undo() { requestHistoryStep(.undo) }
    func redo() { requestHistoryStep(.redo) }

    private func requestHistoryStep(_ direction: VisibleHistoryNavigationDirection) {
        endLayerOpacityChange()
        if isPreparingDocumentEdit { cancelDocumentPreparation(); return }
        if let draft = editableLayerDraft { draft.cancel(); editableLayerDraft = nil; return }
        if branches.importDraft != nil { branches.importDraft = nil; return }
        if selectionRefinementDraft != nil {
            cancelSelectionRefinementPreview()
            if direction == .undo { return }
        }
        if textureAdjustmentSettings != nil {
            finishRecentTextureAdjustment(apply: false)
            if direction == .undo { return }
        }
        discardRecentTextureFill()
        if gradientSession.hasDraft || isApplyingGradientCommit {
            gradientSession.cancel()
            relayIdeationOperation(.cancelGradientSession)
            showStatus(.init(kind: .info, message: "已取消未提交的渐变"))
            return
        }
        if cancelPendingBlockReferenceEditForHistory() { return }
        let auditEnabled = PerformanceAuditStore.shared.isRecordingEnabled
        let startNs = auditEnabled ? DispatchTime.now().uptimeNanoseconds : 0
        defer {
            if auditEnabled {
                let ms = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000
                PerformanceAuditStore.shared.recordDuration(direction == .undo ? "WorkspaceViewModel.undo" : "WorkspaceViewModel.redo", ms: ms)
            }
        }
        ideationBranchActivityHandler?()
        if workspace.toolSession.activeTool == .straightLine,
           straightLineState.phase != .idle {
            cancelStraightLineInteraction()
            return
        }
        guard finishBrushWorkBeforeHistoryNavigation() else { return }
        let handler = direction == .undo ? ideationUndoHandler : ideationRedoHandler
        guard handler?() != true, resolveHistoryEditingBoundary(), permitsSimplePaintingHistoryStep(direction) else { return }
        historyNavigator.step(direction)
    }

    private func resolveHistoryEditingBoundary() -> Bool {
        canvasCropState.cancel()
        guard resolveColorAdjustmentSessionIfNeeded(reason: .historyNavigation),
              resolveCurveAdjustmentSessionIfNeeded(reason: .historyNavigation) else { return false }
        return !resolveTransformSession(reason: .historyNavigation)
    }

    var visibleHistoryTimeline: VisibleHistoryTimeline {
        bootstrap.historyController.visibleTimeline
    }

    var historyStorageSummary: String {
        let history = bootstrap.historyController
        let memory = ByteCountFormatter.string(fromByteCount: Int64(history.residentByteCount), countStyle: .memory)
        let disk = ByteCountFormatter.string(fromByteCount: Int64(history.diskByteCount), countStyle: .file)
        let pending = history.pendingDiskEntryCount > 0 ? " · 正在转存 \(history.pendingDiskEntryCount) 步" : ""
        return "像素历史：内存 \(memory) · 磁盘 \(disk)（\(history.diskEntryCount) 步）\(pending)"
    }

    var historyStorageWarning: String? { bootstrap.historyController.storageWarning }

    func prepareVisibleHistoryPresentation() {
        _ = flushBrushEditingBoundary(reason: "openVisibleHistory")
        historyNavigator.preparePreview(selection: workspace.selection)
    }

    func previewVisibleHistory(toAppliedEntryCount count: Int) {
        if !historyNavigator.isPreviewing { prepareVisibleHistoryPresentation() }
        historyNavigator.previewVisibleHistory(toAppliedEntryCount: count)
    }

    func applyVisibleHistoryPreview() { historyNavigator.applyVisibleHistoryPreview() }
    func cancelVisibleHistoryPreview() { historyNavigator.cancelVisibleHistoryPreview() }

    func navigateVisibleHistory(to entryID: UUID) {
        jumpToHistory(visibleHistoryTimeline.navigationPlan(to: entryID))
    }

    func navigateVisibleHistory(toAppliedEntryCount count: Int) {
        jumpToHistory(visibleHistoryTimeline.navigationPlan(toAppliedEntryCount: count))
    }

    private func jumpToHistory(_ plan: VisibleHistoryNavigationPlan?) {
        guard ideationSession == nil, snapshotCompareSession == nil else {
            showStatus(.init(kind: .info, message: "当前模式下不可跳转编辑历史"))
            return
        }
        historyNavigator.jump(plan)
    }

    @discardableResult
    func checkpointHistoryIfPossible(
        operationKind: String = "generic.checkpoint",
        candidateChangedLayerIDs: [LayerID] = [],
        topologyOperation: Bool = false,
        additionalOperationKinds: [String] = [],
        captureMode: HistoryCaptureMode = .full,
        workspaceOverride: WorkspaceState? = nil,
        pixelRegion: PixelRegion? = nil,
        preparedSnapshots: [LayerHistorySnapshot]? = nil
    ) -> Bool {
        _ = flushBrushEditingBoundary(reason: "checkpointHistoryIfPossible")
        do {
            let snapshots: [LayerHistorySnapshot]
            if let preparedSnapshots { snapshots = preparedSnapshots }
            else if let pixelRegion, case .inPlaceChangedLayers(let ids) = captureMode, ids.count == 1 {
                snapshots = try bootstrap.historyController.snapshots(for: ids[0], region: pixelRegion)
            } else { snapshots = [] }
            try bootstrap.historyController.captureCheckpoint(
                workspaceOverride: workspaceOverride,
                captureMode: captureMode,
                providedLayerSnapshots: snapshots,
                auditContext: HistoryEligibilityAuditContext(
                    operationKind: operationKind,
                    candidateChangedLayerIDs: candidateChangedLayerIDs,
                    candidateChangedLayerIDsKnown: !candidateChangedLayerIDs.isEmpty,
                    comparisonWorkspace: captureHistoryEligibilityComparisonWorkspace(),
                    topologyOperation: topologyOperation,
                    additionalOperationKinds: additionalOperationKinds
                )
            )
            hasUnsavedChanges = true
            canUndo = bootstrap.historyController.canUndo
            canRedo = bootstrap.historyController.canRedo
            return true
        } catch {
            showStatus(.init(kind: .error, message: error.localizedDescription))
            return false
        }
    }

    func noteCanvasContentChanged(changedLayerIDs: Set<LayerID>? = nil) {
        refreshProcessResourceUsage()
        discardRecentTextureFill()
        historyPreviewImageTask?.cancel()
        historyPreviewImageTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            guard let self, !Task.isCancelled, !self.isHistoryNavigating else { return }
            await self.captureCurrentHistoryThumbnail()
        }
        if let changedLayerIDs {
            bootstrap.layerSurfaceStore.markContentUnknown(for: changedLayerIDs, recordsChange: false)
        } else {
            bootstrap.layerSurfaceStore.markContentUnknown(
                for: bootstrap.workspaceStore.state.document.layers.map(\.id), recordsChange: false
            )
        }
        hasUnsavedChanges = true
        documentChangeRevision &+= 1
        canvasContentRevision &+= 1
        luminosityReferenceSourceRevision &+= 1
        scheduleLuminosityCaptureIfNeeded()
        scheduleNavigatorPreviewRefresh()
        syncTimelapseDocumentContext()
        timelapseRecorder.noteCanvasChanged(
            revision: documentChangeRevision,
            documentName: workspace.document.metadata.name,
            documentFileURL: currentProjectURL
        )
        canvasContentChangeHandler?()
    }

    func captureWorkspaceSnapshot() throws -> WorkspaceHistoryEntry {
        _ = flushBrushEditingBoundary(reason: "captureWorkspaceSnapshot")
        return try bootstrap.historyController.captureCurrentEntry()
    }

    func restoreWorkspaceSnapshot(_ entry: WorkspaceHistoryEntry) throws {
        _ = flushBrushEditingBoundary(reason: "restoreWorkspaceSnapshot")
        try bootstrap.historyController.restoreExact(entry: entry)
        refresh()
    }

    func checkpointSelectionChangeIfPossible(previousCommittedShape: SelectionShape?) -> Bool {
        var workspaceSnapshot = workspace
        workspaceSnapshot.selection.committedShape = previousCommittedShape
        workspaceSnapshot.selection.inProgressShape = nil
        workspaceSnapshot.selection.anchorPoint = nil
        workspaceSnapshot.selection.activeKind = nil

        do {
            try bootstrap.historyController.captureCheckpoint(
                workspaceOverride: workspaceSnapshot,
                captureMode: .workspaceOnly,
                affectsDocumentContent: false,
                auditContext: .init(operationKind: "selection.change",
                    candidateChangedLayerIDs: [], candidateChangedLayerIDsKnown: true,
                    comparisonWorkspace: workspace)
            )
            canUndo = bootstrap.historyController.canUndo
            canRedo = bootstrap.historyController.canRedo
            return true
        } catch {
            showStatus(.init(kind: .error, message: error.localizedDescription))
            return false
        }
    }

    func workspaceSnapshotClearingSelection(
        from base: WorkspaceState? = nil
    ) -> WorkspaceState {
        var workspaceSnapshot = base ?? workspace
        workspaceSnapshot.selection.committedShape = nil
        workspaceSnapshot.selection.inProgressShape = nil
        workspaceSnapshot.selection.anchorPoint = nil
        workspaceSnapshot.selection.activeKind = nil
        workspaceSnapshot.selection.activeCombineMode = .replace
        return workspaceSnapshot
    }

    func captureHistoryEligibilityComparisonWorkspace() -> WorkspaceState? {
        bootstrap.historyController.latestUndoWorkspaceForAudit
    }
}

extension WorkspaceViewModel: HistoryNavigationBoundary {
    func prepareHistoryJump() -> Bool {
        finishBrushWorkBeforeHistoryNavigation() && resolveHistoryEditingBoundary()
    }

    func cancelHistoryRasterization() { rasterJobs.cancel() }

    func restorePreviewSelection(_ selection: SelectionState) {
        bootstrap.workspaceStore.updateSelection { $0 = selection }
        refreshLightweight(reason: "visibleHistoryPreview.restoreSelection")
    }

    func publishHistoryStep(restoredPixels: Bool, direction: VisibleHistoryNavigationDirection) {
        noteCanvasContentChanged()
        if restoredPixels { refresh() }
        else { refreshDocumentOverlayOnly() }
        canUndo = bootstrap.historyController.canUndo
        canRedo = bootstrap.historyController.canRedo
        if workspace.toolSession.activeTool == .blockReference {
            blockReferenceEditorState.instruction = direction == .undo ? "已撤销上一项操作。" : "已重做上一项操作。"
        }
    }
}

extension WorkspaceViewModel {
    func isSavedHistoryEntry(_ id: UUID) -> Bool { documentSession.savedHistoryPoint?.entryID == id }
    var isInitialHistorySavepoint: Bool {
        documentSession.savedHistoryPoint?.entryID == nil && documentSession.savedHistoryPoint?.generation == documentRenderGeneration &&
            documentSession.savedHistoryPoint?.contentStateID == bootstrap.historyController.initialVisibleHistoryContentStateID
    }

    func captureCurrentHistoryThumbnail() async {
        guard !isHistoryNavigating, !isWorkflowAdjustmentActive,
              let entry = visibleHistoryTimeline.appliedEntries.last,
              historyPreviewImages[entry.id] == nil else { return }
        let generation = documentRenderGeneration
        let count = visibleHistoryTimeline.currentAppliedEntryCount
        let revision = documentChangeRevision
        guard let image = await currentCanvasPreview(maxDimension: 120),
              generation == documentRenderGeneration, revision == documentChangeRevision, !isHistoryNavigating,
              count == visibleHistoryTimeline.currentAppliedEntryCount,
              entry.id == visibleHistoryTimeline.appliedEntries.last?.id else { return }
        let valid = Set(visibleHistoryTimeline.chronologicalEntries.map(\.id))
        historyPreviewImages = historyPreviewImages.filter { valid.contains($0.key) }
        historyPreviewImages[entry.id] = image
    }

    func currentCanvasPreview(maxDimension: Int) async -> CGImage? {
        guard maxDimension > 0, let texture = try? composites.makeVisibleCompositeTexture(waitUntilCompleted: false, includesLiveBrushContent: true) else { return nil }
        let serializer = WorkspaceUncheckedBox(bootstrap.textureSerializer)
        let textureBox = WorkspaceUncheckedBox(texture)
        return await Task.detached(priority: .utility) {
            guard let snapshot = try? serializer.value.downsampledSnapshot(texture: textureBox.value, divisor: max(1, max(textureBox.value.width, textureBox.value.height) / maxDimension)) else { return nil }
            return SnapshotPreview.snapshotImage(from: snapshot, maxDimension: maxDimension, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        }.value
    }
}
