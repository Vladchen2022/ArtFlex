import ArtFlexPolicies
import ArtFlexLifecycle
import AppKit
@preconcurrency import Metal

extension WorkspaceViewModel {
    func openProject() {
        guard canBeginDocumentPersistence(action: "打开工程") else {
            return
        }
        documentSession.chooseProjectToOpen { [weak self] url in
            self?.beginProjectOpen(from: url, isRecovery: false)
        }
    }

    func openProjectFromExternalURL(_ url: URL) {
        guard let projectURL = FilePanelService.normalizedProjectOpenURL(url) else {
            showStatus(.init(kind: .error, message: "无法识别要打开的 ArtFlex 工程"))
            return
        }
        beginProjectOpen(from: projectURL, isRecovery: false)
    }

    func inspectRecoveryProject() {
        projectAccess.inspectRecovery(using: bootstrap.persistenceController)
    }

    func recoverAutosavedProject() {
        guard documentSession.refreshRecoveryAvailability() else {
            showStatus(.init(kind: .info, message: "没有可恢复的自动保存工程"))
            return
        }
        if let recoverDocumentInNewSession {
            recoverDocumentInNewSession(bootstrap.persistenceController.recoveryProjectURL.deletingLastPathComponent())
        } else { beginProjectOpen(from: nil, isRecovery: true) }
    }

    func discardAutosavedProject() { documentSession.discardAutosavedProject() }

    private func beginProjectOpen(from url: URL?, isRecovery: Bool) {
        if !isRecovery, let url, let openDocumentInNewSession { openDocumentInNewSession(url); return }
        let action = isRecovery ? "恢复工程" : "打开工程"
        guard canBeginDocumentPersistence(action: action) else { return }
        guard !isProjectSaving, !documentSession.isWritingRecovery else {
            showStatus(.init(kind: .info, message: "正在完成工程写入，请稍候再打开其他工程"))
            return
        }
        guard !timelapseRecorder.isBusy else {
            showStatus(.init(kind: .info, message: "正在完成录像帧写入，请稍候再\(action)"))
            return
        }

        continueAfterUnsavedChanges(detail: "打开其他工程前，要先保存当前内容吗？") { [weak self] allowed in
            guard let self, allowed else { return }
            self.loadProjectInBackground(from: url, isRecovery: isRecovery)
        }
    }

    var projectSaveProgress: ProjectReadProgress? { documentSession.saveProgress }
    func cancelProjectSave() { documentSession.cancelSave() }
    var projectOpenProgress: ProjectReadProgress? { documentSession.openProgress }
    func cancelProjectOpen() { documentSession.cancelOpen() }

    func loadProjectInBackground(from url: URL?, isRecovery: Bool,
        recoverySourceRoot: URL? = nil,
        onFailure: ((WorkspaceStatus) -> Void)? = nil) {
        showStatus(.init(kind: .info, message: isRecovery ? "正在验证并恢复工程…" : "正在验证并打开工程…"))
        let openedFromVersion = documentSession.version
        documentSession.open(from: url, isRecovery: isRecovery,
            policy: bootstrap.documentResourceBudgetPolicy, residentBytes: currentProcessInteractiveResidentByteCount(),
            stager: ProjectOpenTextureStager(metal: bootstrap.metalContext, serializer: bootstrap.textureSerializer),
            recoverySourceRoot: recoverySourceRoot
        ) { [weak self] result in
            guard let self else { return }
            let conflict = WorkspaceStatus(kind: .info, message: onFailure == nil
                ? "打开期间画布发生变化，已保留当前工程，请重新打开"
                : "打开期间画布发生变化，请完成编辑后重新打开")
            switch result {
            case .documentChanged:
                self.showStatus(conflict)
                onFailure?(conflict)
            case .failed(let error):
                let status = WorkspaceStatus(kind: error is CancellationError ? .info : .error,
                    message: error is CancellationError ? "已取消打开" : error.localizedDescription)
                self.showStatus(status)
                onFailure?(status)
            case .loaded(let sourceURL, let opened):
                guard self.canBeginDocumentPersistence(action: "打开工程"),
                      self.finishBrushWorkBeforePixelEdit(reason: "project.open"),
                      self.documentSession.version == openedFromVersion else {
                    self.showStatus(conflict)
                    onFailure?(conflict)
                    return
                }
                do {
                    try self.applyOpenedProjectResult(opened, sourceURL: sourceURL, isRecovery: isRecovery)
                }
                catch {
                    let status = WorkspaceStatus(kind: .error, message: error.localizedDescription)
                    self.showStatus(status)
                    onFailure?(status)
                }
            }
        }
    }

    func openProject(from url: URL, isRecovery: Bool) {
        beginProjectOpen(from: url, isRecovery: isRecovery)
    }

    func applyOpenedProjectResult(
        _ result: OpenProjectResult,
        sourceURL: URL,
        isRecovery: Bool
    ) throws {
        let existingWorkspace = workspaceForNewDocumentSession
        var openedWorkspace = Self.workspaceForOpenedProject(
            result.workspace,
            currentWorkspace: existingWorkspace
        )
        if !isRecovery {
            openedWorkspace.document.metadata.name = Self.projectDisplayName(for: sourceURL)
        }
        let stagedLayerTextures = try result.preparedTextures?.textures ?? stageOpenedProjectTextures(
            result.layerSnapshots,
            canvasSize: openedWorkspace.document.canvasSize
        )

        _ = drainPendingBrushCommitsIfNeeded(resetLiveSession: true)
        if isSimplePainting { restoreRegularPaintingTools() }
        pauseDrawingStatsTracking()
        cancelColorAdjustmentSessionIfNeeded(showFeedback: false)
        cancelCurveAdjustmentIfNeeded(showFeedback: false)
        resolveTransformSession(reason: .documentOpen)
        resetTransientDocumentInteractionsForReplacement()
        timelapseRecorder.stopRecording()
        resetSnapshotToolState(resumeTimelapseIfNeeded: false)
        perspectiveGuideMatchState = .init()
        bootstrap.workspaceStore.updateTipImageLibrary { $0 = openedWorkspace.tipImageLibrary }
        bootstrap.workspaceStore.replaceState(openedWorkspace)
        _ = synchronizeTipImageLibraryFromWorkspace(persistIfChanged: false)
        Self.normalizeLegacySelectionIfNeeded(in: bootstrap.workspaceStore)
        bootstrap.layerSurfaceStore.reset()
        _ = bootstrap.layerSurfaceStore.surfaceRecords(
            for: bootstrap.workspaceStore.state.document
        )

        for stagedLayer in stagedLayerTextures {
            switch stagedLayer.resourceKind {
            case .content:
                guard let surfaceID = bootstrap.layerSurfaceStore.surfaceID(for: stagedLayer.layerID) else {
                    throw PersistenceError.invalidProject(
                        "无法恢复图层 \(stagedLayer.layerID.rawValue.uuidString)"
                    )
                }
                bootstrap.layerSurfaceStore.swapTexture(for: surfaceID, with: stagedLayer.texture)
                bootstrap.layerSurfaceStore.compactTexture(for: surfaceID)
            case .mask:
                bootstrap.layerSurfaceStore.setMaskTexture(stagedLayer.texture, for: stagedLayer.layerID)
            }
        }
        bootstrap.textureSerializer.purgeStagingTextures(
            exceeding: bootstrap.workspaceStore.state.document.canvasSize
        )

        bootstrap.persistenceController.didInstallProject(result)
        publishDocumentReplacementRenderState()

        bootstrap.historyController.resetHistory()
        restoreProjectReferenceImages(result.referenceImages)
        restorePersistentSavedSnapshots(result.savedSnapshots)
        documentSession.installFileIdentity(url: isRecovery || result.storageFormat == .legacyJSON ? nil : sourceURL,
                                            revision: result.fileRevision)
        if !isRecovery { projectAccess.record(sourceURL) }
        // Opening is read-only. Finder metadata is updated only after a successful save.
        hasUnsavedChanges = isRecovery
        persistBrushLibrary()
        syncTimelapseDocumentContext()
        syncDrawingStatsDocumentContext()
        let message: String
        if isRecovery {
            message = result.restoredOlderRecovery
                ? "已恢复较早的自动保存版本，请检查画稿内容后另存为正式工程"
                : "已恢复自动保存工程，请另存为正式工程"
        } else if result.storageFormat == .legacyJSON {
            message = "已打开旧版工程，保存时请另存为 .artflex：\(sourceURL.lastPathComponent)"
        } else {
            message = "已打开工程：\(sourceURL.lastPathComponent)"
        }
        showStatus(.init(kind: result.restoredOlderRecovery ? .info : .success, message: message))
        refresh()
        refreshProcessResourceUsage()
    }

    private func stageOpenedProjectTextures(
        _ snapshots: [LayerHistorySnapshot],
        canvasSize: CanvasSize
    ) throws -> [(layerID: LayerID, resourceKind: LayerHistoryResourceKind, texture: MTLTexture)] {
        try snapshots.map { layerSnapshot in
            guard let texture = bootstrap.layerSurfaceStore.makeTexture(
                width: canvasSize.width,
                height: canvasSize.height,
                pixelFormat: layerSnapshot.texture.encoding.metalPixelFormat,
                metal: bootstrap.metalContext
            ) else {
                throw PersistenceError.invalidProject("无法为图层准备纹理")
            }
            try bootstrap.textureSerializer.restore(
                snapshot: layerSnapshot.texture,
                into: texture
            )
            return (layerSnapshot.layerID, layerSnapshot.resourceKind, texture)
        }
    }

    func projectReferenceImagePayloads() throws -> [ProjectReferenceImagePayload] {
        try referenceImageSlots.compactMap { slot in
            guard
                slot.id != luminosityReferenceSlotID,
                let asset = slot.asset,
                let encodedImageData = asset.encodedImageData
            else {
                return nil
            }
            return try ProjectReferenceImagePayload(
                slotIndex: slot.id,
                displayName: asset.fileName,
                originalFilename: asset.fileName,
                typeIdentifier: asset.typeIdentifier,
                pixelWidth: asset.width,
                pixelHeight: asset.height,
                encodedImageData: encodedImageData
            )
        }
    }

    func persistentSavedSnapshotPayloads() -> [PersistentCanvasSnapshotPayload] {
        savedSnapshots.prefix(Self.maxSavedSnapshotCount).map { savedSnapshot in
            PersistentCanvasSnapshotPayload(
                descriptor: PersistentCanvasSnapshotDescriptor(
                    id: savedSnapshot.id,
                    displayName: savedSnapshot.displayName,
                    createdAt: savedSnapshot.createdAt,
                    canvasSize: .init(width: savedSnapshot.snapshot.width, height: savedSnapshot.snapshot.height),
                    pixelResourceID: CanvasPixelResourceID()
                ),
                pixels: savedSnapshot.snapshot
            )
        }
    }

    func restorePersistentSavedSnapshots(
        _ payloads: [PersistentCanvasSnapshotPayload]
    ) {
        cancelPendingSnapshotSave()
        cancelPendingSnapshotComparePreparation(resumeTimelapseIfNeeded: false)
        cancelSnapshotPreviewPreparationTasks()
        snapshotCompareSession = nil
        savedSnapshots = payloads
            .prefix(Self.maxSavedSnapshotCount)
            .map { payload in
                CanvasSavedSnapshot(
                    id: payload.descriptor.id,
                    displayName: payload.descriptor.displayName,
                    createdAt: payload.descriptor.createdAt,
                    snapshot: payload.pixels,
                    thumbnailImage: SnapshotPreview.snapshotImage(
                        from: payload.pixels,
                        maxDimension: Self.savedSnapshotThumbnailDimension
                    )
                )
            }
    }

    func restoreProjectReferenceImages(_ payloads: [ProjectReferenceImagePayload]) {
        referenceImageUpgradeTasks.values.forEach { $0.cancel() }
        referenceImageUpgradeTasks.removeAll()
        luminosityCaptureTask?.cancel()
        luminosityCaptureTask = nil
        isCanvasLuminosityReferenceActive = false
        luminosityReferenceSlotID = nil
        referenceImageLoadingSlotIDs.removeAll()
        referenceImageSlots = Self.makeDefaultReferenceImageSlots()
        selectedReferenceImageSlotID = nil
        referenceImagePreviewColor = nil

        for payload in payloads.sorted(by: {
            $0.descriptor.slotIndex < $1.descriptor.slotIndex
        }) {
            let slotID = payload.descriptor.slotIndex
            guard referenceImageSlots.indices.contains(slotID) else { continue }
            guard let asset = ReferenceImageAsset.decode(
                from: payload.encodedImageData,
                fileName: payload.descriptor.originalFilename,
                maxDimension: 768
            ) else {
                continue
            }
            replaceReferenceImageSlotAsset(asset, at: slotID)
            if selectedReferenceImageSlotID == nil {
                selectedReferenceImageSlotID = slotID
            }
        }
    }
}
