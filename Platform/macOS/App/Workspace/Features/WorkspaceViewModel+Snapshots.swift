import AppKit
@preconcurrency import Metal

extension WorkspaceViewModel {
    func savedSnapshot(with id: UUID) -> CanvasSavedSnapshot? {
        savedSnapshots.first { $0.id == id }
    }

    func savedSnapshotDisplayIndex(for id: UUID) -> Int? {
        guard let index = savedSnapshots.firstIndex(where: { $0.id == id }) else {
            return nil
        }
        return index + 1
    }

    func handleSnapshotSavePrimaryAction() {
        guard snapshotCompareSession == nil else { return }
        guard ideationSession == nil else {
            showStatus(.init(kind: .info, message: "方案试探期间不可使用快照保存"))
            return
        }

        if savedSnapshots.count >= Self.maxSavedSnapshotCount {
            openSnapshotCompare()
            return
        }

        guard ensureDocumentResourceBudget(
            additionalSavedSnapshots: 1,
            action: "保存画布快照"
        ) else { return }

        do {
            _ = flushBrushEditingBoundary(reason: "handleSnapshotSavePrimaryAction")
            let snapshot = try makeVisibleCompositeSnapshot()
            let savedSnapshot = makeSavedCanvasSnapshot(from: snapshot, includesPreviewImage: false)
            savedSnapshots.append(savedSnapshot)
            hasUnsavedChanges = true
            showStatus(.init(kind: .success, message: "已保存快照（\(savedSnapshots.count)/\(Self.maxSavedSnapshotCount)）"))
        } catch {
            showStatus(.init(kind: .error, message: error.localizedDescription))
        }
    }

    func requestSnapshotSavePrimaryAction() {
        guard !isSavingSnapshot else { return }
        guard !isPreparingSnapshotCompare else { return }
        guard snapshotCompareSession == nil else { return }
        guard ideationSession == nil else {
            showStatus(.init(kind: .info, message: "方案试探期间不可使用快照保存"))
            return
        }

        if savedSnapshots.count >= Self.maxSavedSnapshotCount {
            requestOpenSnapshotCompare()
            return
        }

        guard ensureDocumentResourceBudget(
            additionalSavedSnapshots: 1,
            action: "保存画布快照"
        ) else { return }

        do {
            _ = flushBrushEditingBoundary(reason: "requestSnapshotSavePrimaryAction")
            let composite = try composites.submitComposite(document: bootstrap.workspaceStore.state.document, includesLiveBrushContent: false)
            let serializerBox = WorkspaceUncheckedBox(bootstrap.textureSerializer)
            let documentID = workspace.document.metadata.drawingStatsID

            snapshotSaveRequestID &+= 1
            let requestID = snapshotSaveRequestID
            isSavingSnapshot = true
            showStatus(.init(kind: .info, message: "正在保存快照…"))

            snapshotSaveTask = Task { [weak self] in
                let result = await Task.detached(priority: .userInitiated) {
                    Result {
                        try serializerBox.value.snapshot(texture: composite.completedTexture())
                    }
                }.value

                guard let self, self.snapshotSaveRequestID == requestID else { return }
                self.snapshotSaveTask = nil
                self.isSavingSnapshot = false
                guard !Task.isCancelled else { return }
                guard self.workspace.document.metadata.drawingStatsID == documentID else { return }

                do {
                    let savedSnapshot = self.makeSavedCanvasSnapshot(
                        from: try result.get(),
                        includesPreviewImage: false
                    )
                    guard self.savedSnapshots.count < Self.maxSavedSnapshotCount else { return }
                    self.savedSnapshots.append(savedSnapshot)
                    self.hasUnsavedChanges = true
                    self.showStatus(
                        .init(
                            kind: .success,
                            message: "已保存快照（\(self.savedSnapshots.count)/\(Self.maxSavedSnapshotCount)）"
                        )
                    )
                } catch {
                    self.showStatus(.init(kind: .error, message: error.localizedDescription))
                }
            }
        } catch {
            showStatus(.init(kind: .error, message: error.localizedDescription))
        }
    }

    func requestOpenSnapshotCompare() {
        guard !isPreparingSnapshotCompare else { return }
        guard !isSavingSnapshot else {
            showStatus(.init(kind: .info, message: "快照保存完成后再进入对比"))
            return
        }
        guard snapshotCompareSession == nil else {
            showStatus(.init(kind: .info, message: "快照对比已开启"))
            return
        }
        guard ideationSession == nil else {
            showStatus(.init(kind: .info, message: "方案试探期间不可进入快照对比"))
            return
        }
        guard !savedSnapshots.isEmpty else {
            showStatus(.init(kind: .info, message: "当前还没有已保存的快照"))
            return
        }

        do {
            _ = flushBrushEditingBoundary(reason: "requestOpenSnapshotCompare")
            suspendTimelapseForSnapshotCompareIfNeeded()
            let composite = try composites.submitComposite(document: bootstrap.workspaceStore.state.document, includesLiveBrushContent: false)
            let serializerBox = WorkspaceUncheckedBox(bootstrap.textureSerializer)
            let documentID = workspace.document.metadata.drawingStatsID

            snapshotComparePreparationRequestID &+= 1
            let requestID = snapshotComparePreparationRequestID
            isPreparingSnapshotCompare = true
            showStatus(.init(kind: .info, message: "正在准备快照对比…"))

            snapshotComparePreparationTask = Task { [weak self] in
                let result = await Task.detached(priority: .userInitiated) {
                    Result {
                        try serializerBox.value.snapshot(texture: composite.completedTexture())
                    }
                }.value

                guard let self, self.snapshotComparePreparationRequestID == requestID else { return }
                self.snapshotComparePreparationTask = nil
                self.isPreparingSnapshotCompare = false
                guard !Task.isCancelled else {
                    self.resumeTimelapseAfterSnapshotCompareIfNeeded()
                    return
                }
                guard self.workspace.document.metadata.drawingStatsID == documentID else {
                    self.resumeTimelapseAfterSnapshotCompareIfNeeded()
                    return
                }

                do {
                    let frozenSnapshot = self.makeSavedCanvasSnapshot(
                        from: try result.get(),
                        includesPreviewImage: false
                    )
                    self.snapshotCompareSession = SnapshotCompareSessionState(
                        frozenCurrentSnapshot: frozenSnapshot
                    )
                    self.prepareFrozenSnapshotPreviewIfNeeded(for: frozenSnapshot)
                    self.showStatus(.init(kind: .success, message: "已进入快照对比"))
                } catch {
                    self.resumeTimelapseAfterSnapshotCompareIfNeeded()
                    self.showStatus(.init(kind: .error, message: error.localizedDescription))
                }
            }
        } catch {
            resumeTimelapseAfterSnapshotCompareIfNeeded()
            showStatus(.init(kind: .error, message: error.localizedDescription))
        }
    }

    func openSnapshotCompare(frozenSnapshotOverride: CanvasSavedSnapshot? = nil) {
        guard snapshotCompareSession == nil else {
            showStatus(.init(kind: .info, message: "快照对比已开启"))
            return
        }
        guard ideationSession == nil else {
            showStatus(.init(kind: .info, message: "方案试探期间不可进入快照对比"))
            return
        }
        guard !savedSnapshots.isEmpty else {
            showStatus(.init(kind: .info, message: "当前还没有已保存的快照"))
            return
        }

        do {
            _ = flushBrushEditingBoundary(reason: "openSnapshotCompare")
            suspendTimelapseForSnapshotCompareIfNeeded()
            let frozenSnapshot: CanvasSavedSnapshot
            if let frozenSnapshotOverride {
                frozenSnapshot = frozenSnapshotOverride
            } else {
                frozenSnapshot = makeSavedCanvasSnapshot(
                    from: try makeVisibleCompositeSnapshot(),
                    includesPreviewImage: false
                )
            }
            snapshotCompareSession = SnapshotCompareSessionState(frozenCurrentSnapshot: frozenSnapshot)
            prepareFrozenSnapshotPreviewIfNeeded(for: frozenSnapshot)
            showStatus(.init(kind: .success, message: "已进入快照对比"))
        } catch {
            resumeTimelapseAfterSnapshotCompareIfNeeded()
            showStatus(.init(kind: .error, message: error.localizedDescription))
        }
    }

    func cancelSnapshotCompare() {
        guard snapshotCompareSession != nil else { return }
        cancelSnapshotPreviewPreparationTasks()
        snapshotCompareSession = nil
        resumeTimelapseAfterSnapshotCompareIfNeeded()
        showStatus(.init(kind: .info, message: "已退出快照对比"))
    }

    func clearSavedSnapshots() {
        let wasSaving = isSavingSnapshot
        cancelPendingSnapshotSave()
        cancelPendingSnapshotComparePreparation(resumeTimelapseIfNeeded: true)
        guard !savedSnapshots.isEmpty else {
            showStatus(
                .init(
                    kind: .info,
                    message: wasSaving ? "已取消快照保存" : "当前没有可清空的快照"
                )
            )
            return
        }

        savedSnapshots.removeAll()
        hasUnsavedChanges = true
        cancelSnapshotPreviewPreparationTasks()
        if snapshotCompareSession != nil {
            snapshotCompareSession = nil
            resumeTimelapseAfterSnapshotCompareIfNeeded()
        }
        showStatus(.init(kind: .info, message: "已清空全部快照"))
    }

    func deleteSavedSnapshot(_ id: UUID) {
        guard let index = savedSnapshots.firstIndex(where: { $0.id == id }) else {
            return
        }
        savedSnapshots.remove(at: index)
        hasUnsavedChanges = true
        cancelSavedSnapshotPreviewPreparationTask(for: id)
        snapshotCompareSession?.removeSnapshot(id)

        if savedSnapshots.isEmpty, snapshotCompareSession != nil {
            snapshotCompareSession = nil
            resumeTimelapseAfterSnapshotCompareIfNeeded()
            showStatus(.init(kind: .info, message: "已删除最后一张快照，并退出快照对比"))
        } else {
            showStatus(.init(kind: .info, message: "已删除快照"))
        }
    }

    func selectSavedSnapshotForCompare(_ id: UUID?) {
        snapshotCompareSession?.selectedSnapshotID = id
    }

    func assignSavedSnapshot(_ id: UUID, to slot: SnapshotCompareSlot) {
        guard savedSnapshot(with: id) != nil else { return }
        snapshotCompareSession?.assignSnapshot(id, to: slot)
        prepareSavedSnapshotPreviewIfNeeded(for: id)
    }

    func clearSavedSnapshotCompareSlot(_ slot: SnapshotCompareSlot) {
        snapshotCompareSession?.clearSlot(slot)
    }

    func applySelectedSavedSnapshotToMainCanvas() {
        guard
            let session = snapshotCompareSession,
            let selectedSnapshotID = session.selectedSnapshotID,
            let savedSnapshot = savedSnapshot(with: selectedSnapshotID)
        else {
            showStatus(.init(kind: .info, message: "请先选择一个快照"))
            return
        }

        do {
            _ = flushBrushEditingBoundary(reason: "applySelectedSavedSnapshotToMainCanvas")
            let labelIndex = savedSnapshotDisplayIndex(for: selectedSnapshotID) ?? savedSnapshots.count
            try appendCompositeSnapshotAsNewLayer(
                savedSnapshot.snapshot,
                named: "快照 \(labelIndex)",
                fitWithinCanvas: true
            )
            cancelSnapshotPreviewPreparationTasks()
            snapshotCompareSession = nil
            resumeTimelapseAfterSnapshotCompareIfNeeded(recordCurrentCanvas: true)
            showStatus(.init(kind: .success, message: "已将快照 \(labelIndex) 应用于主画布"))
        } catch {
            showStatus(.init(kind: .error, message: error.localizedDescription))
        }
    }

    func exportSavedSnapshotsToDisk() {
        guard !savedSnapshots.isEmpty else {
            showStatus(.init(kind: .info, message: "当前没有可导出的快照"))
            return
        }

        bootstrap.filePanelService.presentDirectorySelectionPanel(
            title: "选择快照导出文件夹",
            prompt: "导出",
            completion: documentScopedFileSelection { owner, url in
                if let url { owner.exportSavedSnapshots(to: url) }
            }
        )
    }

    private func exportSavedSnapshots(to directoryURL: URL) {
        let defaultDirectoryName = "\(workspace.document.metadata.name)-快照"
        let exportEntries = savedSnapshots.enumerated().map { index, entry in
            (index: index, snapshot: entry.snapshot)
        }
        let boxedExporter = WorkspaceUncheckedBox(bootstrap.pngExporter)
        showStatus(.init(kind: .info, message: "正在导出 \(exportEntries.count) 个快照..."))

        Task { [weak self] in
            guard let self else { return }
            let result = await Task.detached(priority: .utility) {
                Result {
                    for entry in exportEntries {
                        let outputURL = directoryURL
                            .appendingPathComponent("\(defaultDirectoryName)-\(entry.index + 1).png")
                        try boxedExporter.value.export(snapshot: entry.snapshot, to: outputURL)
                    }
                }
            }.value

            do {
                try result.get()
                self.showStatus(.init(kind: .success, message: "已导出 \(exportEntries.count) 个快照"))
            } catch {
                self.showStatus(.init(kind: .error, message: error.localizedDescription))
            }
        }
    }

    private func suspendTimelapseForSnapshotCompareIfNeeded() {
        shouldResumeTimelapseAfterSnapshotCompare = timelapseRecorder.isRecording
        guard shouldResumeTimelapseAfterSnapshotCompare else { return }
        timelapseRecorder.stopRecording()
    }

    private func resumeTimelapseAfterSnapshotCompareIfNeeded(recordCurrentCanvas: Bool = false) {
        guard shouldResumeTimelapseAfterSnapshotCompare else { return }
        shouldResumeTimelapseAfterSnapshotCompare = false

        syncTimelapseDocumentContext()
        do {
            _ = try timelapseRecorder.startRecording(
                documentName: workspace.document.metadata.name,
                documentFileURL: currentProjectURL
            )
            if recordCurrentCanvas {
                timelapseRecorder.noteCanvasChanged(
                    revision: documentChangeRevision,
                    documentName: workspace.document.metadata.name,
                    documentFileURL: currentProjectURL
                )
            }
        } catch {
            showStatus(.init(kind: .error, message: "恢复录像失败：\(error.localizedDescription)"))
        }
    }

    func resetSnapshotToolState(resumeTimelapseIfNeeded: Bool) {
        cancelPendingSnapshotSave()
        cancelPendingSnapshotComparePreparation(resumeTimelapseIfNeeded: false)
        savedSnapshots.removeAll()
        cancelSnapshotPreviewPreparationTasks()
        snapshotCompareSession = nil
        if resumeTimelapseIfNeeded {
            resumeTimelapseAfterSnapshotCompareIfNeeded()
        } else {
            shouldResumeTimelapseAfterSnapshotCompare = false
        }
    }

    func cancelPendingSnapshotSave() {
        snapshotSaveRequestID &+= 1
        snapshotSaveTask?.cancel()
        snapshotSaveTask = nil
        isSavingSnapshot = false
    }

    func cancelPendingSnapshotComparePreparation(resumeTimelapseIfNeeded: Bool) {
        let wasPreparing = isPreparingSnapshotCompare
        snapshotComparePreparationRequestID &+= 1
        snapshotComparePreparationTask?.cancel()
        snapshotComparePreparationTask = nil
        isPreparingSnapshotCompare = false

        guard wasPreparing else { return }
        if resumeTimelapseIfNeeded {
            resumeTimelapseAfterSnapshotCompareIfNeeded()
        } else {
            shouldResumeTimelapseAfterSnapshotCompare = false
        }
    }

    private func makeSavedCanvasSnapshot(
        from snapshot: LayerTextureSnapshot,
        includesPreviewImage: Bool
    ) -> CanvasSavedSnapshot {
        CanvasSavedSnapshot(
            displayName: "快照 \(savedSnapshots.count + 1)",
            snapshot: snapshot,
            thumbnailImage: SnapshotPreview.snapshotImage(from: snapshot, maxDimension: Self.savedSnapshotThumbnailDimension),
            previewImage: includesPreviewImage
                ? SnapshotPreview.snapshotImage(from: snapshot, maxDimension: Self.snapshotComparePreviewDimension)
                : nil
        )
    }

    private func prepareSavedSnapshotPreviewIfNeeded(for id: UUID) {
        guard snapshotPreviewPreparationTasks[id] == nil else { return }
        guard let snapshot = savedSnapshot(with: id), snapshot.previewImage == nil else { return }

        let sourceSnapshot = snapshot.snapshot
        let previewDimension = Self.snapshotComparePreviewDimension
        snapshotPreviewPreparationTasks[id] = Task.detached(priority: .utility) { [sourceSnapshot] in
            let image = SnapshotPreview.snapshotImage(
                from: sourceSnapshot,
                maxDimension: previewDimension
            )

            await MainActor.run { [weak self] in
                guard let self else { return }
                guard !Task.isCancelled else {
                    self.snapshotPreviewPreparationTasks[id] = nil
                    return
                }
                guard let updatedIndex = self.savedSnapshots.firstIndex(where: { $0.id == id }) else {
                    self.snapshotPreviewPreparationTasks[id] = nil
                    return
                }

                var updatedSnapshots = self.savedSnapshots
                if updatedSnapshots[updatedIndex].previewImage == nil {
                    updatedSnapshots[updatedIndex].previewImage = image
                    self.savedSnapshots = updatedSnapshots
                }
                self.snapshotPreviewPreparationTasks[id] = nil
            }
        }
    }

    private func prepareFrozenSnapshotPreviewIfNeeded(for snapshot: CanvasSavedSnapshot) {
        guard snapshot.previewImage == nil else { return }

        frozenSnapshotPreviewPreparationTask?.cancel()
        let snapshotID = snapshot.id
        let sourceSnapshot = snapshot.snapshot
        let previewDimension = Self.snapshotComparePreviewDimension

        frozenSnapshotPreviewPreparationTask = Task.detached(priority: .utility) { [sourceSnapshot] in
            let image = SnapshotPreview.snapshotImage(
                from: sourceSnapshot,
                maxDimension: previewDimension
            )

            await MainActor.run { [weak self] in
                guard let self else { return }
                guard !Task.isCancelled else {
                    self.frozenSnapshotPreviewPreparationTask = nil
                    return
                }
                guard let session = self.snapshotCompareSession else {
                    self.frozenSnapshotPreviewPreparationTask = nil
                    return
                }
                guard session.frozenCurrentSnapshot.id == snapshotID else {
                    self.frozenSnapshotPreviewPreparationTask = nil
                    return
                }

                var updatedSnapshot = session.frozenCurrentSnapshot
                if updatedSnapshot.previewImage == nil {
                    updatedSnapshot.previewImage = image
                    session.updateFrozenCurrentSnapshot(updatedSnapshot)
                }
                self.frozenSnapshotPreviewPreparationTask = nil
            }
        }
    }

    private func cancelSavedSnapshotPreviewPreparationTask(for id: UUID) {
        snapshotPreviewPreparationTasks[id]?.cancel()
        snapshotPreviewPreparationTasks[id] = nil
    }

    func cancelSnapshotPreviewPreparationTasks() {
        for task in snapshotPreviewPreparationTasks.values {
            task.cancel()
        }
        snapshotPreviewPreparationTasks.removeAll()

        frozenSnapshotPreviewPreparationTask?.cancel()
        frozenSnapshotPreviewPreparationTask = nil
    }
}
