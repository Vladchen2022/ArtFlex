import Foundation
import ArtFlexLifecycle

@MainActor
protocol HistoryNavigationBoundary: AnyObject {
    var hasPendingBrushWork: Bool { get }
    func prepareHistoryJump() -> Bool
    func cancelHistoryRasterization()
    func publishHistoryStep(restoredPixels: Bool, direction: VisibleHistoryNavigationDirection)
    func restorePreviewSelection(_ selection: SelectionState)
    func showStatus(_ status: WorkspaceStatus)
}

/// Coordinates publication of history only. Pixel capture, disk preparation and
/// inverse restoration remain the responsibility of HistoryController.
@MainActor
final class WorkspaceHistoryNavigator {
    private let history: HistoryController
    private let documentSession: WorkspaceDocumentSession
    private weak var editor: (any HistoryNavigationBoundary)?
    private let onChange: () -> Void
    private var historyPreviewOrigin: HistoryPreviewOrigin?
    private var historyNavigationTask: Task<Void, Never>?
    private var historyNavigationRequestID: UUID? { didSet { onChange() } }
    private(set) var visibleHistoryPreviewTargetCount: Int? { didSet { onChange() } }
    private(set) var isApplyingHistoryState = false
    var isHistoryNavigating: Bool { historyNavigationRequestID != nil }
    var isPreviewing: Bool { historyPreviewOrigin != nil }
    private var visibleHistoryTimeline: VisibleHistoryTimeline { history.visibleTimeline }

    init(history: HistoryController, session: WorkspaceDocumentSession,
         editor: any HistoryNavigationBoundary, onChange: @escaping () -> Void) {
        self.history = history
        self.documentSession = session
        self.editor = editor
        self.onChange = onChange
    }

    private func showStatus(_ status: WorkspaceStatus) { editor?.showStatus(status) }

    func preparePreview(selection: SelectionState) {
        guard !isPreviewing, !isHistoryNavigating else { return }
        historyPreviewOrigin = .init(stateID: history.currentStateID, wasDirty: documentSession.hasUnsavedChanges,
                                     selection: selection)
        visibleHistoryPreviewTargetCount = visibleHistoryTimeline.currentAppliedEntryCount
    }

    func previewVisibleHistory(toAppliedEntryCount targetCount: Int) {
        guard isPreviewing else { return }
        guard let plan = visibleHistoryTimeline.navigationPlan(toAppliedEntryCount: targetCount) else {
            showStatus(.init(kind: .info, message: "历史记录已经变化，请重新打开预览"))
            return
        }
        if performVisibleHistoryNavigation(plan, showsCompletionStatus: false) {
            visibleHistoryPreviewTargetCount = targetCount
        }
    }

    func applyVisibleHistoryPreview() {
        guard !isHistoryNavigating else { return }
        guard let origin = historyPreviewOrigin else { return }
        let changed = history.currentStateID != origin.stateID
        historyPreviewOrigin = nil
        visibleHistoryPreviewTargetCount = nil
        documentSession.setDirty(changed || origin.wasDirty)
        documentSession.reconcileSavedHistoryPoint()
        showStatus(.init(
            kind: .info,
            message: changed ? "已应用预览中的历史状态" : "画布保持在原历史状态"
        ))
    }

    func cancelVisibleHistoryPreview() {
        cancelPendingHistoryNavigation()
        guard let origin = historyPreviewOrigin else { return }
        guard let plan = history.navigationPlan(toStateID: origin.stateID) else {
            abandonUnreachableHistoryPreview()
            return
        }
        if plan.totalStepCount > 1 || history.makePreparation(direction: plan.direction)?.requiresBackgroundPreparation == true {
            startPreparedHistoryNavigation(direction: plan.direction, steps: plan.totalStepCount) { [weak self] in
                self?.finishCancellingVisibleHistoryPreview()
            }
            return
        }
        guard performVisibleHistoryNavigation(plan, showsCompletionStatus: false) else {
            // A failed restore is retryable. Setting the edit-facing dirty property
            // here would discard the very preview the user is trying to cancel.
            documentSession.setDirty(true)
            return
        }
        finishCancellingVisibleHistoryPreview()
    }

    private func abandonUnreachableHistoryPreview() {
        abandonHistoryPreviewForEditing()
        showStatus(.init(kind: .error, message: "原历史状态已不可恢复，已保留当前画布，请保存工程"))
    }

    private func finishCancellingVisibleHistoryPreview() {
        guard let origin = historyPreviewOrigin, origin.stateID == history.currentStateID else {
            abandonUnreachableHistoryPreview()
            return
        }
        editor?.restorePreviewSelection(origin.selection)
        historyPreviewOrigin = nil
        visibleHistoryPreviewTargetCount = nil
        documentSession.setDirty(origin.wasDirty)
        showStatus(.init(kind: .info, message: "已退出历史预览，画布已恢复"))
    }

    func jump(_ plan: VisibleHistoryNavigationPlan?) {
        guard let plan else {
            showStatus(.init(kind: .info, message: "历史记录已经变化，请重新选择"))
            return
        }
        _ = performVisibleHistoryNavigation(plan)
    }

    @discardableResult
    private func performVisibleHistoryNavigation(_ plan: VisibleHistoryNavigationPlan,
                                                 showsCompletionStatus: Bool = true) -> Bool {
        guard plan.totalStepCount > 0 else { return true }
        guard editor?.prepareHistoryJump() == true else { return false }
        return execute(plan.direction, steps: plan.totalStepCount, feedback: showsCompletionStatus ? .jump : .preview)
    }

    func step(_ direction: VisibleHistoryNavigationDirection) {
        _ = execute(direction, steps: 1, feedback: .step)
    }

    private enum Feedback { case step, jump, preview }

    private func execute(_ direction: VisibleHistoryNavigationDirection, steps: Int, feedback: Feedback) -> Bool {
        guard direction != .none, steps > 0, editor != nil else { return false }
        if steps > 1 || history.makePreparation(direction: direction)?.requiresBackgroundPreparation == true {
            startPreparedHistoryNavigation(direction: direction, steps: steps)
            return false
        }
        // A later, synchronous request also supersedes an older asynchronous jump.
        if isHistoryNavigating { cancelPendingHistoryNavigation() }
        let undo = direction == .undo
        let metadataOnly = undo ? history.nextUndoRestoresWorkspaceOnly : history.nextRedoRestoresWorkspaceOnly
        do {
            let changed = try undo ? history.undo() : history.redo()
            if changed { publish(restoredPixels: !metadataOnly, direction: direction) }
            switch feedback {
            case .step:
                let message = undo ? (changed ? "已撤销" : "没有可撤销的操作") : (changed ? "已重做" : "没有可重做的操作")
                showStatus(.init(kind: .info, message: message))
            case .jump:
                if changed { showStatus(.init(kind: .info, message: "已跳转到所选历史状态")) }
            case .preview: break
            }
            return changed
        } catch {
            showStatus(.init(kind: .error, message: error.localizedDescription))
            return false
        }
    }

    private func publish(restoredPixels: Bool, direction: VisibleHistoryNavigationDirection) {
        isApplyingHistoryState = true
        defer { isApplyingHistoryState = false }
        editor?.publishHistoryStep(restoredPixels: restoredPixels, direction: direction)
        documentSession.reconcileSavedHistoryPoint()
        if isPreviewing { visibleHistoryPreviewTargetCount = visibleHistoryTimeline.currentAppliedEntryCount }
    }

    func reset() {
        cancelPendingHistoryNavigation()
        historyPreviewOrigin = nil
        visibleHistoryPreviewTargetCount = nil
    }

    func abandonHistoryPreviewForEditing() {
        cancelPendingHistoryNavigation()
        historyPreviewOrigin = nil
        visibleHistoryPreviewTargetCount = nil
        documentSession.setDirty(true)
    }

    func cancelPendingHistoryNavigation() {
        historyNavigationRequestID = nil
        historyNavigationTask?.cancel()
        historyNavigationTask = nil
    }

    private func startPreparedHistoryNavigation(direction: VisibleHistoryNavigationDirection,
        steps: Int, completion: (() -> Void)? = nil) {
        cancelPendingHistoryNavigation()
        let requestID = UUID()
        historyNavigationRequestID = requestID
        editor?.cancelHistoryRasterization()
        let version = documentSession.version
        let validation = Result { () throws -> HistoryNavigationValidation? in
            guard steps > 1 else { return nil }
            let current = visibleHistoryTimeline.currentAppliedEntryCount
            let target = direction == .undo ? current - steps : current + steps
            guard let plan = visibleHistoryTimeline.navigationPlan(toAppliedEntryCount: target) else { throw CancellationError() }
            return try history.makeNavigationValidation(plan)
        }
        showStatus(.init(kind: .info, message: "正在准备历史记录…"))
        historyNavigationTask = Task { [weak self] in
            guard let self else { return }
            var expectedVersion = version
            var applied = 0
            defer {
                if self.historyNavigationRequestID == requestID {
                    self.historyNavigationRequestID = nil
                    self.historyNavigationTask = nil
                }
            }
            do {
                if let validation = try validation.get() { try await validation.validate() }
                try Task.checkCancellation()
                guard self.historyNavigationRequestID == requestID,
                      self.documentSession.version == expectedVersion else { throw CancellationError() }
                for _ in 0..<steps {
                    try Task.checkCancellation()
                    guard let preparation = self.history.makePreparation(direction: direction) else { break }
                    let prepared = try await preparation.prepare()
                    try Task.checkCancellation()
                    guard self.historyNavigationRequestID == requestID,
                          self.documentSession.version == expectedVersion,
                          self.editor?.hasPendingBrushWork == false else { throw CancellationError() }
                    guard try self.history.applyPrepared(prepared) else { throw CancellationError() }
                    applied += 1
                    self.showStatus(.init(kind: .info, message: "历史跳转 \(applied) / \(steps)"))
                    self.publish(restoredPixels: true, direction: direction)
                    expectedVersion = self.documentSession.version
                    await Task.yield()
                }
                // An edit, cancellation or tab close can happen during the last yield.
                try Task.checkCancellation()
                guard self.historyNavigationRequestID == requestID, self.editor != nil,
                      self.documentSession.version == expectedVersion else { return }
                guard applied == steps else { throw CancellationError() }
                self.showStatus(.init(kind: .info, message: direction == .undo ? "已撤销" : "已重做"))
                completion?()
            } catch is CancellationError {
                if self.historyNavigationRequestID == requestID {
                    self.showStatus(.init(kind: .info, message: "历史准备已取消，保留当前画布状态"))
                }
            } catch {
                guard self.historyNavigationRequestID == requestID else { return }
                // Each published step already reconciles the saved state. A failed
                // read or restore publishes nothing and must keep that result.
                self.showStatus(.init(kind: .error, message: error.localizedDescription))
            }
        }
    }
}
