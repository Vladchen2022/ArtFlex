import AppKit
import ArtFlexLifecycle
import ArtFlexPolicies

@MainActor
protocol WorkspacePersistenceBoundary: AnyObject {
    func canBeginDocumentPersistence(action: String) -> Bool
    func prepareProjectSave(to url: URL, compatibilityCopy: Bool) -> ProjectSaveRequest?
    func prepareRecoveryCapture() throws -> QueuedRecoveryCapture
    func finishRecoveryBrushWork() -> Bool
    func claimDocumentFile(_ url: URL) throws -> UUID
    func didSaveProject()
    func refreshProcessResourceUsage()
    func showStatus(_ status: WorkspaceStatus)
    var persistenceEditingActivity: PersistenceEditingActivity { get }
    var isBrowsingHistory: Bool { get }
    var isTimelapseBusy: Bool { get }
    var hasPendingBrushCommits: Bool { get }
}

/// One owner per open document, independent of which tab is frontmost.
/// File claims outlive the editor until the accepted write has finished.
@MainActor
final class WorkspaceDocumentSession {
    private weak var editor: (any WorkspacePersistenceBoundary)?
    private let panels: FilePanelService
    private let persistence: PersistenceController
    private let registry: DocumentFileRegistry
    private let store: WorkspaceStore
    private let history: HistoryController
    private let lifecycle = DocumentLifecycleCoordinator()
    private let saving: ProjectSaveCoordinator
    private let opening = ProjectOpenCoordinator()
    private let recovery: RecoveryAutosaveCoordinator
    let projectAccess = ProjectAccessController()
    private var savedFileRevision: ProjectFileRevision?
    private(set) var savedHistoryPoint: WorkspaceHistorySavepoint?
    private var externalRevision: UInt64 = 0
    private var deferred = DeferredDocumentWrites()
    private(set) var hasRecoveryProject: Bool { didSet { onChange() } }
    private let onChange: () -> Void

    init(editor: any WorkspacePersistenceBoundary, persistence: PersistenceController,
         store: WorkspaceStore, history: HistoryController, registry: DocumentFileRegistry,
         panels: FilePanelService, onChange: @escaping () -> Void) {
        self.editor = editor
        self.persistence = persistence
        self.store = store
        self.history = history
        self.registry = registry
        self.panels = panels
        self.onChange = onChange
        hasRecoveryProject = persistence.hasRecoveryProject
        saving = ProjectSaveCoordinator(persistenceController: persistence)
        recovery = RecoveryAutosaveCoordinator(persistence: persistence, lifecycle: lifecycle)
        lifecycle.onStateChange = onChange
        opening.onStateChange = onChange
        saving.onStateChange = onChange
        lifecycle.onDirtyStateChange = { [weak self] dirty in
            self?.recovery.dirtyStateChanged(dirty)
            if !dirty { self?.deferred.cancelRecovery() }
        }
        recovery.schedule.onDeadline = { [weak self] in self?.performRecoveryAutosave(generation: $0) }
        recovery.onWriteFinished = { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let installed):
                if installed { self.hasRecoveryProject = true }
            case .failure(let error):
                self.showStatus(.init(kind: .error, message: "自动恢复保存失败，已有副本保留；请手动保存工程：\(error.localizedDescription)"))
            }
            self.resumeDeferredWrites(after: .recovery)
        }
    }

    var version: DocumentVersion { lifecycle.version }
    var currentProjectURL: URL? { lifecycle.projectURL }
    var hasUnsavedChanges: Bool { lifecycle.isDirty }
    var isProjectSaving: Bool { saving.isSaving }
    var isProjectOpening: Bool { opening.isOpening }
    var isChoosingSaveLocation: Bool { lifecycle.isChoosingSaveLocation }
    var isTransitionPending: Bool { lifecycle.isTransitionPending }
    var isWritingRecovery: Bool { recovery.isWriting }
    var shouldDeferRecording: Bool { isWritingRecovery || deferred.isWaitingForRecording }
    var saveProgress: ProjectReadProgress? { saving.progress }
    var openProgress: ProjectReadProgress? { opening.progress }
    func cancelSave() { saving.cancel() }
    func cancelOpen() { opening.cancel() }
    func noteExternalChange() { externalRevision &+= 1 }

    func setDirty(_ dirty: Bool) {
        lifecycle.setDirty(dirty)
        if !dirty { savedHistoryPoint = captureSavedHistoryPoint() }
    }

    func captureSavedHistoryPoint() -> WorkspaceHistorySavepoint {
        .init(generation: version.generation, contentStateID: history.currentContentStateID,
              entryID: history.visibleTimeline.appliedEntries.last?.id,
              document: store.state.document, externalRevision: externalRevision)
    }

    func reconcileSavedHistoryPoint() {
        if savedHistoryPoint?.matches(generation: version.generation, contentStateID: history.currentContentStateID,
                                      document: store.state.document, externalRevision: externalRevision) == true {
            lifecycle.setDirty(false)
        }
    }

    func didReplaceDocument() {
        deferred = .init()
        recovery.invalidate()
        savedHistoryPoint = nil
        savedFileRevision = nil
        externalRevision = 0
        lifecycle.projectURL = nil
        lifecycle.didReplaceDocument()
    }

    func installFileIdentity(url: URL?, revision: ProjectFileRevision?) {
        savedFileRevision = url == nil ? nil : revision
        lifecycle.projectURL = url
    }

    func close() {
        deferred = .init()
        recovery.invalidate()
        opening.cancel()
        editor = nil
        try? persistence.discardRecoveryProject()
    }

    private func showStatus(_ status: WorkspaceStatus) { editor?.showStatus(status) }

    func chooseProjectToOpen(_ selected: @escaping (URL) -> Void) {
        guard !lifecycle.isChoosingOpenLocation else { return }
        lifecycle.isChoosingOpenLocation = true
        let generation = version.generation
        panels.presentProjectOpenPanel { [weak self] url in
            guard let self else { return }
            self.lifecycle.isChoosingOpenLocation = false
            guard self.version.generation == generation, self.editor != nil else { return }
            guard let url else {
                self.showStatus(.init(kind: .info, message: "已取消打开工程"))
                return
            }
            selected(url)
        }
    }

    func open(from url: URL?, isRecovery: Bool, policy: DocumentResourceBudgetPolicy, residentBytes: Int,
              stager: ProjectOpenTextureStager, recoverySourceRoot: URL?,
              completion: @escaping (ProjectOpenCompletion) -> Void) {
        guard let editor else { completion(.documentChanged); return }
        let claim: UUID?
        do { claim = try !isRecovery ? url.map { try editor.claimDocumentFile($0) } : nil }
        catch { completion(.failed(error)); return }
        let registry = self.registry
        let accepted = opening.start(from: url, isRecovery: isRecovery, persistence: persistence, policy: policy,
            currentResidentBytes: residentBytes, lifecycle: lifecycle, stager: stager, recoverySourceRoot: recoverySourceRoot
        ) { result in
            defer { if let claim { registry.release(claim) } }
            completion(result)
        }
        if !accepted {
            if let claim { registry.release(claim) }
            completion(.failed(CanvasResourceError(message: "正在打开其他工程")))
        }
    }

    @discardableResult
    func save(asNewFile: Bool = false, compatibilityCopy: Bool = false, completion: ((Bool) -> Void)? = nil) -> Bool {
        guard let editor else { completion?(false); return false }
        guard !isProjectSaving, !lifecycle.isChoosingSaveLocation else {
            showStatus(.init(kind: .info, message: "正在选择保存位置或保存工程，请稍候"))
            completion?(false)
            return false
        }
        guard editor.canBeginDocumentPersistence(action: "保存工程") else { completion?(false); return false }

        if let blocker = DeferredDocumentWrites.blocker(recording: editor.isTimelapseBusy, recovering: recovery.isWriting) {
            let queued = deferred.requestSave(after: blocker, mayDefer: completion == nil && !asNewFile && !compatibilityCopy)
            let message: String
            switch blocker {
            case .recording: message = queued ? "录像帧写入完成后将立即保存工程" : "正在完成录像写入，请稍后再试"
            case .recovery: message = queued ? "自动恢复写入完成后将立即保存工程" : "正在完成自动恢复写入，请稍后再试"
            }
            showStatus(.init(kind: .info, message: message))
            completion?(false)
            return queued
        }
        if !asNewFile, let url = currentProjectURL {
            startProjectSave(to: url, completion: completion)
        } else {
            lifecycle.isChoosingSaveLocation = true
            let generation = version.generation
            panels.presentProjectSavePanel(defaultName: store.state.document.metadata.name + (compatibilityCopy ? "-兼容副本" : asNewFile ? "-副本" : "")) { [weak self] url in
                guard let self else { completion?(false); return }
                self.lifecycle.isChoosingSaveLocation = false
                guard self.version.generation == generation else { completion?(false); return }
                guard let url else {
                    self.showStatus(.init(kind: .info, message: "已取消工程保存"))
                    completion?(false)
                    return
                }
                self.startProjectSave(to: url, compatibilityCopy: compatibilityCopy, completion: completion)
            }
        }
        return true
    }

    private func startProjectSave(to url: URL, compatibilityCopy: Bool = false, completion: ((Bool) -> Void)?) {
        guard let editor else { completion?(false); return }
        let registry = self.registry
        let claim: UUID
        let revision: ProjectFileRevision
        do {
            if compatibilityCopy, let source = currentProjectURL, ProjectFileAccess.sameFile(source, url) {
                throw CanvasResourceError(message: "兼容副本需要单独的文件名")
            }
            revision = try currentProjectURL.map { ProjectFileAccess.sameFile($0, url) } == true
                ? (savedFileRevision ?? ProjectFileRevision.read(url)) : ProjectFileRevision.read(url)
            claim = try editor.claimDocumentFile(url)
        } catch {
            showStatus(.init(kind: .error, message: error.localizedDescription)); completion?(false); return
        }
        guard var prepared = editor.prepareProjectSave(to: url, compatibilityCopy: compatibilityCopy) else { registry.release(claim); completion?(false); return }
        prepared.expectedFileRevision = revision
        let request = prepared
        showStatus(.init(kind: .info, message: "正在保存工程：\(request.url.lastPathComponent)"))
        let accepted = saving.start(request) { [weak self] result in
            defer { registry.release(claim) }
            guard let self else { completion?(false); return }
            if compatibilityCopy {
                switch result {
                case .success:
                    self.showStatus(.init(kind: .success, message: "已导出兼容工程副本：" + url.lastPathComponent))
                    completion?(true)
                case .failure(let error):
                    self.showStatus(.init(kind: .error, message: error.localizedDescription))
                    completion?(false)
                }
            } else {
                let saved = self.finishProjectSave(request, result: result)
                completion?(saved)
            }
        }
        if !accepted { registry.release(claim); completion?(false) }
    }

    private func finishProjectSave(
        _ prepared: ProjectSaveRequest,
        result: Result<ProjectWriteOutcome, Error>
    ) -> Bool {
        defer { editor?.refreshProcessResourceUsage() }
        guard editor != nil, prepared.documentGeneration == version.generation else { return false }
        do {
            let outcome = try result.get()
            projectAccess.record(prepared.url)
            let previewPNGData = outcome.previewPNGData
            _ = lifecycle.acceptSave(
                of: .init(generation: prepared.documentGeneration, editRevision: prepared.editRevision), to: prepared.url)
            savedFileRevision = outcome.fileRevision
            store.updateDocument { $0.metadata.name = prepared.savedDocumentName }
            var thumbnailApplied = false
            if let previewPNGData {
                // setIcon changes the file modification date on macOS. Verify and account
                // for that owned metadata write under the same native file coordination.
                do {
                    savedFileRevision = try ProjectFileAccess.write(prepared.url) { coordinated in
                        try outcome.fileRevision?.verify(at: coordinated)
                        thumbnailApplied = panels.applyProjectThumbnail(previewPNGData, to: coordinated)
                        return try ProjectFileRevision.read(coordinated)
                    }
                    persistence.didWriteFinderThumbnail(previous: outcome.fileRevision, current: savedFileRevision)
                } catch { thumbnailApplied = false }
            }
            savedHistoryPoint = prepared.historyPoint
            reconcileSavedHistoryPoint()
            if !hasUnsavedChanges {
                do {
                    try persistence.discardRecoveryProject()
                    hasRecoveryProject = false
                } catch {
                    hasRecoveryProject = persistence.hasRecoveryProject
                }
            }
            editor?.didSaveProject()
            var suffix = hasUnsavedChanges ? "；保存后又有新改动" : ""
            if previewPNGData != nil, !thumbnailApplied {
                suffix += "；Finder 缩略图更新失败"
            }
            if let versionBackupWarning = outcome.versionBackupWarning {
                suffix += "；\(versionBackupWarning)"
            }
            showStatus(.init(
                kind: .success,
                message: "已保存工程：\(prepared.url.lastPathComponent)\(suffix)"
            ))
            return !hasUnsavedChanges
        } catch {
            showStatus(.init(kind: error is CancellationError ? .info : .error,
                message: error is CancellationError ? "已取消保存，原工程保持不变" : error.localizedDescription))
            return false
        }
    }

    func refreshRecoveryAvailability() -> Bool {
        hasRecoveryProject = persistence.hasRecoveryProject
        return hasRecoveryProject
    }

    func discardAutosavedProject() {
        recovery.invalidate(resetDeadline: false)
        do {
            try persistence.discardRecoveryProject()
            hasRecoveryProject = false
            showStatus(.init(kind: .info, message: "已丢弃自动恢复工程"))
        } catch {
            showStatus(.init(kind: .error, message: error.localizedDescription))
        }
    }

    func scheduleRecoveryAutosave(delay: Duration = .seconds(30)) {
        recovery.schedule.schedule(delay: delay)
    }

    private func performRecoveryAutosave(generation: UInt64) {
        guard let editor, hasUnsavedChanges, !editor.isBrowsingHistory else { return }
        guard !editor.isTimelapseBusy else {
            deferred.deferRecovery()
            return
        }
        deferred.cancelRecovery()
        guard !isProjectSaving, !lifecycle.isChoosingSaveLocation, !recovery.isWriting,
              !isProjectOpening, !lifecycle.isTransitionPending, !panels.isPresentingDialog,
              !DocumentPersistencePolicy.blocksAutomaticCapture(editor.persistenceEditingActivity) else {
            scheduleRecoveryAutosave(delay: .seconds(15))
            return
        }

        if editor.hasPendingBrushCommits {
            let now = ContinuousClock().now
            if let forcedDeadline = recovery.schedule.forcedDeadline,
               now < forcedDeadline {
                scheduleRecoveryAutosave(delay: .seconds(15))
                return
            }

            // Recent brush jobs are intentionally retained for short-lived
            // post-stroke adjustment. Once maximum autosave deferral expires,
            // commit them at this idle boundary so recovery can represent the
            // visible canvas instead of retrying forever.
            recovery.suppressScheduling = true
            let finished = editor.finishRecoveryBrushWork()
            recovery.suppressScheduling = false
            guard finished, !editor.hasPendingBrushCommits else {
                scheduleRecoveryAutosave(delay: .seconds(15))
                return
            }
        }

        do {
            let capture = try editor.prepareRecoveryCapture()
            try recovery.write(capture, scheduleGeneration: generation)
        } catch {
            showStatus(.init(kind: .error, message: "无法准备自动恢复副本；请手动保存工程：\(error.localizedDescription)"))
            scheduleRecoveryAutosave(delay: .seconds(30))
        }
    }

    func recordingBecameIdle() { resumeDeferredWrites(after: .recording) }

    private func resumeDeferredWrites(after blocker: DeferredDocumentWrites.Blocker) {
        let next = deferred.resume(after: blocker)
        if next.save { save() }
        if next.recovery && hasUnsavedChanges { scheduleRecoveryAutosave(delay: .zero) }
    }

    func confirmTransition(detail: String, pending: Bool, completion: @escaping (Bool) -> Void) {
        guard !lifecycle.isTransitionPending,
              !isProjectSaving, !lifecycle.isChoosingSaveLocation,
              !recovery.isWriting,
              !panels.isPresentingDialog else {
            showStatus(.init(kind: .info, message: "请等待当前文件操作完成；当前工程已保留"))
            completion(false)
            return
        }
        lifecycle.confirmTransition(
            hasPendingEdits: pending,
            isBusy: false,
            presentDecision: { reply in
                panels.presentUnsavedChangesConfirmation(
                    message: "当前画布有未保存内容", detail: detail
                ) { response in
                    switch response {
                    case .alertFirstButtonReturn: reply(.save)
                    case .alertSecondButtonReturn: reply(.discard)
                    default: reply(.cancel)
                    }
                }
            },
            save: { [weak self] finish in
                guard let self else { finish(false); return }
                self.save(completion: finish)
            }, completion: completion)
    }

#if DEBUG
    var testRecovery: RecoveryAutosaveCoordinator { recovery }
#endif
}
