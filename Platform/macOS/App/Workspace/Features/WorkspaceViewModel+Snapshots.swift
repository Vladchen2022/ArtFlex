import AppKit
@preconcurrency import Metal

extension WorkspaceViewModel {
    var savedSnapshotCount: Int {
        savedSnapshots.count
    }

    var isSnapshotCompareActive: Bool {
        snapshotCompareSession != nil
    }

    var isSavingSnapshot: Bool { snapshots.capture == .save }
    var isPreparingSnapshotCompare: Bool { snapshots.capture == .compare }
    var snapshotCompareSession: SnapshotCompareSessionState? { snapshots.comparison }
    var savedSnapshots: [CanvasSavedSnapshot] { snapshots.saved }

    func savedSnapshot(with id: UUID) -> CanvasSavedSnapshot? {
        savedSnapshots.first { $0.id == id }
    }

    func savedSnapshotDisplayIndex(for id: UUID) -> Int? {
        guard let index = savedSnapshots.firstIndex(where: { $0.id == id }) else {
            return nil
        }
        return index + 1
    }

    func handleSnapshotSavePrimaryAction() { saveSnapshot(inBackground: false) }
    func requestSnapshotSavePrimaryAction() { saveSnapshot(inBackground: true) }

    private func saveSnapshot(inBackground: Bool) {
        guard snapshots.capture == nil, snapshotCompareSession == nil else { return }
        guard ideationSession == nil else {
            showStatus(.init(kind: .info, message: "方案试探期间不可使用快照保存"))
            return
        }
        if savedSnapshots.count >= WorkspaceSnapshots.limit {
            beginSnapshotCompare(inBackground: inBackground)
            return
        }
        guard ensureDocumentResourceBudget(additionalSavedSnapshots: 1, action: "保存画布快照") else { return }
        captureSnapshot(.save, inBackground: inBackground)
    }

    func requestOpenSnapshotCompare() { beginSnapshotCompare(inBackground: true) }

    func openSnapshotCompare(frozenSnapshotOverride: CanvasSavedSnapshot? = nil) {
        beginSnapshotCompare(inBackground: false, frozen: frozenSnapshotOverride)
    }

    private func beginSnapshotCompare(inBackground: Bool, frozen: CanvasSavedSnapshot? = nil) {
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
        captureSnapshot(.compare, inBackground: inBackground, frozen: frozen)
    }

    private func captureSnapshot(_ purpose: WorkspaceSnapshots.Capture, inBackground: Bool,
                                 frozen: CanvasSavedSnapshot? = nil) {
        guard flushBrushEditingBoundary(reason: purpose == .save ? "saveSnapshot" : "compareSnapshots") else { return }
        if purpose == .compare { suspendTimelapseForSnapshotCompareIfNeeded() }
        let generation = documentRenderGeneration
        let publish: (Result<LayerTextureSnapshot, Error>) -> Void = { [weak self] result in
            guard let self, self.documentRenderGeneration == generation else { return }
            do {
                let pixels = try result.get()
                switch purpose {
                case .save:
                    guard self.snapshots.append(pixels) else { return }
                    self.hasUnsavedChanges = true
                    self.showStatus(.init(kind: .success,
                        message: "已保存快照（\(self.savedSnapshots.count)/\(WorkspaceSnapshots.limit)）"))
                case .compare:
                    self.snapshots.compare(with: frozen ?? self.snapshots.makeSnapshot(pixels))
                    self.showStatus(.init(kind: .success, message: "已进入快照对比"))
                }
            } catch {
                if purpose == .compare { self.resumeTimelapseAfterSnapshotCompareIfNeeded() }
                self.showStatus(.init(kind: .error, message: error.localizedDescription))
            }
        }
        if let frozen { publish(.success(frozen.snapshot)); return }
        guard inBackground else { publish(Result { try makeVisibleCompositeSnapshot() }); return }
        do {
            let composite = try composites.submitComposite(document: bootstrap.workspaceStore.state.document,
                                                            includesLiveBrushContent: false)
            let serializer = WorkspaceUncheckedBox(bootstrap.textureSerializer)
            showStatus(.init(kind: .info, message: purpose == .save ? "正在保存快照…" : "正在准备快照对比…"))
            snapshots.capture(purpose, read: {
                try serializer.value.snapshot(texture: composite.completedTexture())
            }, completion: publish)
        } catch { publish(.failure(error)) }
    }

    func cancelSnapshotCompare() {
        guard snapshotCompareSession != nil else { return }
        snapshots.closeComparison()
        resumeTimelapseAfterSnapshotCompareIfNeeded()
        showStatus(.init(kind: .info, message: "已退出快照对比"))
    }

    func clearSavedSnapshots() {
        let wasSaving = isSavingSnapshot
        if isSavingSnapshot { snapshots.cancelCapture() }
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

        snapshots.restore([])
        hasUnsavedChanges = true
        resumeTimelapseAfterSnapshotCompareIfNeeded()
        showStatus(.init(kind: .info, message: "已清空全部快照"))
    }

    func deleteSavedSnapshot(_ id: UUID) {
        guard savedSnapshot(with: id) != nil else { return }
        let comparing = snapshotCompareSession != nil || isPreparingSnapshotCompare
        snapshots.remove(id)
        hasUnsavedChanges = true
        if savedSnapshots.isEmpty, comparing {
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
        snapshots.assign(id, to: slot)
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
            guard flushBrushEditingBoundary(reason: "applySelectedSavedSnapshotToMainCanvas") else { return }
            let labelIndex = savedSnapshotDisplayIndex(for: selectedSnapshotID) ?? savedSnapshots.count
            try appendCompositeSnapshotAsNewLayer(
                savedSnapshot.snapshot,
                named: "快照 \(labelIndex)",
                fitWithinCanvas: true
            )
            snapshots.closeComparison()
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
        snapshots.restore([])
        if resumeTimelapseIfNeeded {
            resumeTimelapseAfterSnapshotCompareIfNeeded()
        } else {
            shouldResumeTimelapseAfterSnapshotCompare = false
        }
    }

    func cancelPendingSnapshotComparePreparation(resumeTimelapseIfNeeded: Bool) {
        guard isPreparingSnapshotCompare else { return }
        snapshots.cancelCapture()
        if resumeTimelapseIfNeeded {
            resumeTimelapseAfterSnapshotCompareIfNeeded()
        } else {
            shouldResumeTimelapseAfterSnapshotCompare = false
        }
    }
}
