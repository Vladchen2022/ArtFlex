import ArtFlexPolicies
import ArtFlexLifecycle
import AppKit

extension WorkspaceViewModel {
    @discardableResult
    // A true return means the request was accepted, not that data is on disk.
    // Only completion(true) permits a destructive document transition.
    func saveProject(asNewFile: Bool = false, completion: ((Bool) -> Void)? = nil) -> Bool {
        documentSession.save(asNewFile: asNewFile, compatibilityCopy: false, completion: completion)
    }

    @discardableResult
    func exportCompatibleProjectCopy(completion: ((Bool) -> Void)? = nil) -> Bool {
        documentSession.save(asNewFile: true, compatibilityCopy: true, completion: completion)
    }

    func prepareProjectSave(to url: URL, compatibilityCopy: Bool) -> ProjectSaveRequest? {
        refreshProcessResourceUsage()
        let audit = PerformanceAuditStore.shared
        let recording = audit.isRecordingEnabled
        let start = recording ? DispatchTime.now().uptimeNanoseconds : 0
        defer {
            if recording {
                audit.recordDuration("ProjectSave.prepareOnMain", ms: Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
            }
        }
        guard canBeginDocumentPersistence(action: "保存工程") else {
            return nil
        }
        guard resolveColorAdjustmentSessionIfNeeded(reason: .persistence) else {
            return nil
        }
        guard resolveCurveAdjustmentSessionIfNeeded(reason: .persistence) else {
            return nil
        }
        if straightLineState.phase == .pending,
           !commitPendingStraightLine() {
            return nil
        }
        _ = flushBrushEditingBoundary(reason: "saveProject")
        guard
            straightLineState.phase != .pending,
            !bootstrap.strokeEngine.hasPendingBrushWork,
            !bootstrap.strokeEngine.hasPendingBrushCommitJobs
        else {
            showStatus(.init(kind: .error, message: "仍有笔触尚未完成，工程未保存"))
            return nil
        }
        pauseDrawingStatsTracking()
        let savedDocumentName = Self.projectDisplayName(for: url)

        do {
            let previewTexture = try? composites.makeVisibleCompositeTexture(waitUntilCompleted: false)
            var capture = try bootstrap.persistenceController.enqueueProjectCapture(
                referenceImages: try projectReferenceImagePayloads(),
                savedSnapshots: persistentSavedSnapshotPayloads(),
                previewTexture: previewTexture, formalDestination: compatibilityCopy ? nil : url
            )
            if isSimplePainting { capture.workspace.toolSession = workspaceForNewDocumentSession.toolSession }
            // The live document name/path change only after the archive is safely written.
            capture.workspace.document.metadata.name = savedDocumentName
            return ProjectSaveRequest(
                url: url,
                capture: capture,
                savedDocumentName: savedDocumentName,
                historyPoint: compatibilityCopy ? nil : documentSession.captureSavedHistoryPoint(),
                recordsVersionBackup: !compatibilityCopy,
                editRevision: documentSession.version.editRevision,
                documentGeneration: documentRenderGeneration
            )
        } catch {
            showStatus(.init(kind: .error, message: error.localizedDescription))
            return nil
        }
    }

    func applicationDidResignActiveForPersistence() {
        pauseDrawingStatsTracking()
        guard hasUnsavedChanges else { return }
        documentSession.scheduleRecoveryAutosave(delay: .zero)
    }

    var persistenceEditingActivity: PersistenceEditingActivity {
        var activity = editingSessions.persistenceActivity
        if branches.importDraft != nil || layerExchange.isBusy { activity.insert(.gesture) }
        if historyNavigator.isPreviewing { activity.insert(.historyPreview) }
        if isSavingSnapshot || isPreparingSnapshotCompare || isRasterExporting { activity.insert(.snapshotOrExport) }
        if bootstrap.strokeEngine.hasPendingBrushWork { activity.insert(.brushInput) }
        return activity
    }

    func documentPersistenceBlockReason(action: String) -> String? {
        guard !isWorkflowAdjustmentActive else {
            return "请先应用或取消当前调整，再\(action)"
        }
        guard !isHistoryNavigating else {
            return "正在准备历史记录，请稍后再\(action)"
        }
        guard !persistenceEditingActivity.contains(.historyPreview) else {
            return "请先取消历史预览或应用此状态，再\(action)"
        }
        guard !isProjectSaving, !documentSession.isChoosingSaveLocation else {
            return "工程正在保存，请稍候再\(action)"
        }
        guard !bootstrap.filePanelService.isPresentingDialog else {
            return "请先完成或取消当前文件窗口，再\(action)"
        }
        guard !isProjectOpening else {
            return "工程正在打开，请稍候"
        }
        if let blocker = DocumentPersistencePolicy.manualBlocker(for: persistenceEditingActivity) {
            let message: String
            switch blocker {
            case .historyPreview: message = "请先取消历史预览或应用此状态，再\(action)"
            case .pixelCommit: message = "正在完成画布操作，请稍后再\(action)"
            case .transform: message = "请先确认或取消自由变形，再\(action)"
            case .snapshotOrExport: message = "正在完成快照或导出，请稍后再\(action)"
            case .pattern: message = "请先确认或取消图案放置，再\(action)"
            case .gradient: message = "请先应用或取消渐变，再\(action)"
            case .crop: message = "请先应用或取消画布裁剪，再\(action)"
            case .gesture: message = "请先完成或取消当前绘图手势，再\(action)"
            }
            return message
        }
        return nil
    }

    func canBeginDocumentPersistence(action: String) -> Bool {
        guard let reason = documentPersistenceBlockReason(action: action) else { return true }
        showStatus(.init(kind: .info, message: reason))
        return false
    }

    func confirmCloseOrQuitIfNeeded(completion: @escaping (Bool) -> Void) {
        guard canBeginDocumentPersistence(action: "退出") else { completion(false); return }
        guard !isRasterExporting else {
            showStatus(.init(kind: .info, message: "正在选择导出位置或写入图片，请完成或取消后再退出"))
            completion(false); return
        }
        pauseDrawingStatsTracking()
        guard resolveColorAdjustmentSessionIfNeeded(reason: .closeOrQuit) else {
            completion(false); return
        }
        guard resolveCurveAdjustmentSessionIfNeeded(reason: .closeOrQuit) else {
            completion(false); return
        }
        _ = flushBrushEditingBoundary(reason: "closeTimelapse")
        timelapseRecorder.stopRecording()
        guard !timelapseRecorder.isBusy else {
            showStatus(.init(kind: .info, message: "正在完成录像写入或导出，请稍候再退出"))
            completion(false); return
        }
        continueAfterUnsavedChanges(detail: "退出前，要先保存当前内容吗？", completion: completion)
    }

    func continueAfterUnsavedChanges(detail: String, completion: @escaping (Bool) -> Void) {
        let hasPendingAdjustment =
            colorAdjustmentSession?.hasPendingCommittedEffect == true ||
            curveAdjustmentSession?.hasPendingCommittedEffect == true
        documentSession.confirmTransition(detail: detail,
            pending: hasPendingAdjustment || straightLineState.phase == .pending, completion: completion)
    }

    nonisolated static func projectDisplayName(for url: URL) -> String {
        var name = url.deletingPathExtension().lastPathComponent
        if name.lowercased().hasSuffix(".artflex") {
            name.removeLast(".artflex".count)
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "未命名" : trimmed
    }
}

extension WorkspaceViewModel: WorkspacePersistenceBoundary {
    var isBrowsingHistory: Bool { historyNavigator.isPreviewing || isHistoryNavigating }
    var isTimelapseBusy: Bool { timelapseRecorder.isBusy }
    var hasPendingBrushCommits: Bool { bootstrap.strokeEngine.hasPendingBrushCommitJobs }

    func finishRecoveryBrushWork() {
        _ = flushBrushEditingBoundary(reason: "recoveryAutosave.maximumDeferral")
    }

    func prepareRecoveryCapture() throws -> QueuedRecoveryCapture {
        try bootstrap.persistenceController.enqueueIncrementalRecovery(
            referenceImages: try projectReferenceImagePayloads(),
            savedSnapshots: persistentSavedSnapshotPayloads(),
            previewTexture: try? composites.makeVisibleCompositeTexture(waitUntilCompleted: false)
        )
    }

    func claimDocumentFile(_ url: URL) throws -> UUID {
        try bootstrap.documentFiles.claim(url, for: self)
    }

    func didSaveProject() {
        refreshDocumentOverlayOnly()
        libraries.saveBrushes()
        syncTimelapseDocumentContext()
        syncDrawingStatsDocumentContext()
    }
}
