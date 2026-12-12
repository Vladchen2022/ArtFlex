import ArtFlexPolicies
import ArtFlexLifecycle
import AppKit
@preconcurrency import Metal

// Branch orchestration lives in WorkspaceBranchController; these methods own document publication.
extension WorkspaceViewModel {
    var branchDocumentVersion: DocumentVersion { documentSession.version }
    var documentFileURL: URL? { currentProjectURL }

    func branchRecoveryRoot(sessionID: UUID, index: Int) -> URL {
        bootstrap.persistenceController.recoveryProjectURL.deletingLastPathComponent()
            .appendingPathComponent("Branches", isDirectory: true).appendingPathComponent(sessionID.uuidString, isDirectory: true)
            .appendingPathComponent(String(index), isDirectory: true)
    }

    func copyBranchAuxiliaryAssets(from source: WorkspaceViewModel) {
        referenceImageSlots = source.referenceImageSlots
        selectedReferenceImageSlotID = source.selectedReferenceImageSlotID
        snapshots.restore(source.savedSnapshots)
    }

    func captureForBranch() throws -> QueuedProjectCapture {
        guard !isWorkflowAdjustmentActive, canBeginDocumentPersistence(action: "保留方案"),
              finishBrushWorkBeforePixelEdit(reason: "branch.capture") else {
            throw CanvasResourceError(message: "请先完成当前编辑，再保存方案")
        }
        var capture = try bootstrap.persistenceController.enqueueProjectCapture(referenceImages: projectReferenceImagePayloads(),
            savedSnapshots: persistentSavedSnapshotPayloads(), previewTexture: try? composites.makeVisibleCompositeTexture(waitUntilCompleted: false))
        capture.workspace.document.storedBranches = nil
        return capture
    }

    @discardableResult
    func commitBranchShelfChange(adding branch: StoredIdeationBranch) -> Bool {
        guard ensureDocumentResourceBudget(additionalEditableSources: [branch.project], action: "保存方案") else { return false }
        return commitBranchShelfChange { $0.append(branch) }
    }

    @discardableResult
    func commitBranchShelfChange(_ change: (inout [StoredIdeationBranch]) -> Void) -> Bool {
        var updated = workspace.document.storedBranches ?? []
        change(&updated)
        guard updated != (workspace.document.storedBranches ?? []), updated.count <= 8 else { return false }
        guard checkpointHistoryIfPossible(operationKind: "branch.shelf", captureMode: .topologyDelta(changedLayerIDs: [])) else { return false }
        bootstrap.workspaceStore.updateDocument { $0.storedBranches = updated.isEmpty ? nil : updated }
        noteCanvasContentChanged(changedLayerIDs: [])
        refresh()
        return true
    }

    func importBranchLayers(_ payload: ProjectArchivePayload, selected: Set<LayerID>, name: String, expectedVersion: DocumentVersion) -> Bool {
        guard !isSimplePainting else {
            showStatus(.init(kind: .info, message: "请先退出简易模式，再接收其他文档的图层"))
            return false
        }
        guard documentSession.version == expectedVersion else {
            showStatus(.init(kind: .error, message: "主稿已改变，请重新选择需要合入的图层")); return false
        }
        do {
            let plan = try LayerSubsetImport.prepare(source: payload, selected: selected, destination: workspace.document, name: name)
            let added = plan.document.layers.filter { plan.importedLayerIDs.contains($0.id) }
            guard ensureDocumentResourceBudget(additionalPaintLayers: added.filter(\.isPaintLayer).count,
                additionalMasks: added.filter { $0.mask != nil }.count,
                additionalEditableSources: added.flatMap { $0.editableContent?.assets ?? [] }, action: "合入方案图层") else { return false }
            let prepared = try LayerImportSurfaceBuilder.prepare(document: plan.document, snapshots: plan.snapshots, metal: bootstrap.metalContext,
                serializer: bootstrap.textureSerializer, existingDocument: workspace.document, existingSurfaces: bootstrap.layerSurfaceStore)
            guard checkpointHistoryIfPossible(operationKind: "branch.importLayers", topologyOperation: true,
                captureMode: .topologyDelta(changedLayerIDs: [])) else { return false }
            bootstrap.workspaceStore.updateDocument { $0 = plan.document }
            bootstrap.layerSurfaceStore.adoptContents(of: prepared)
            bootstrap.strokeEngine.resetBrushPipelineState()
            ideationSession = nil
            noteCanvasContentChanged(changedLayerIDs: plan.importedLayerIDs)
            refresh(invalidatedLayerIDs: plan.importedLayerIDs)
            resumeTimelapseAfterIdeationIfNeeded(recordCurrentCanvas: true)
            showStatus(.init(kind: .success, message: "已将方案图层加入“\(name)”组，可撤销此次合入"))
            return true
        } catch { showStatus(.init(kind: .error, message: error.localizedDescription)); return false }
    }

    func beginStoredBranchEditing(_ payload: ProjectArchivePayload) throws {
        guard ideationSession == nil, !isWorkflowAdjustmentActive else { throw CanvasResourceError(message: "请先结束当前编辑") }
        let document = payload.package.document
        let assessment = bootstrap.documentResourceBudgetPolicy.assess(canvasSize: document.canvasSize,
            paintLayerCount: document.paintLayers.count, maskCount: document.paintLayers.filter { $0.mask != nil }.count,
            savedSnapshotCount: payload.savedSnapshots.count, knownSnapshotByteCounts: payload.savedSnapshots.map { $0.pixels.pixelData.count },
            additionalWorkingBytes: currentProcessInteractiveResidentByteCount(),
            pixelFormat: document.colorStandard.pixelFormat, editableSourceBytes: document.editableSourceByteCounts.archive,
            editableSourceResidentBytes: document.editableSourceByteCounts.resident)
        guard assessment.isSupported else { throw CanvasResourceError(message: assessment.rejectionReason ?? "方案超过设备预算") }
        let surfaces = try LayerImportSurfaceBuilder.prepare(document: document, snapshots: payload.package.layerSnapshots,
            metal: bootstrap.metalContext, serializer: bootstrap.textureSerializer)
        let base = try makeVisibleCompositeTexture()
        let session = try IdeationSessionState(hostViewModel: self, sourceWorkspace: payload.package.workspaceState,
            sourceLayerSurfaceStore: surfaces, baseCompositeTexture: base, metalContext: bootstrap.metalContext,
            sharedMetalServices: bootstrap.sharedMetalServices)
        for branch in session.branches {
            branch.viewModel.restoreProjectReferenceImages(payload.referenceImages)
            branch.viewModel.restorePersistentSavedSnapshots(payload.savedSnapshots)
        }
        suspendTimelapseForIdeationIfNeeded()
        ideationSession = session
        showStatus(.init(kind: .success, message: "已载入保存的方案，主稿保持独立"))
    }
}
