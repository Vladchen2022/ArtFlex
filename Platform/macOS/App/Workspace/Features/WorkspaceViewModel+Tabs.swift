import ArtFlexPolicies
import ArtFlexLifecycle
import AppKit

// Session ownership stays outside the large editor; only editing boundaries live here.
extension WorkspaceViewModel {
    func prepareForDocumentTabSwitch() -> Bool {
        endLayerOpacityChange()
        momentaryTools.restore()
        editingSessions.layerPickContext = nil
        guard canBeginDocumentPersistence(action: "切换文档"),
              finishBrushWorkBeforePixelEdit(reason: "document.switch") else { return false }
        bootstrap.persistenceController.purgeSaveResourceCache()
        bootstrap.strokeEngine.purgeTransientPreviewTexturesIfIdle()
        return true
    }
    func applyImportedExchange(_ result: OpenProjectResult, sourceURL: URL) throws {
        try applyOpenedProjectResult(result, sourceURL: sourceURL, isRecovery: true)
        presentWorkspaceStatus(kind: .success, message: "已导入分层工程，请另存为 .artflex；外部软件的混合显示可能有差异")
    }

    func loadProjectForDocumentSession(from url: URL, onFailure: @escaping (WorkspaceStatus) -> Void) {
        loadProjectInBackground(from: url, isRecovery: false, onFailure: onFailure)
    }
    func loadRecoveryForDocumentSession(from root: URL, onFailure: @escaping (WorkspaceStatus) -> Void) {
        loadProjectInBackground(from: nil, isRecovery: true, recoverySourceRoot: root, onFailure: onFailure)
    }
    func finishDocumentSessionClose() {
        isSessionActive = false
        bootstrap.documentFiles.unregister(self)
        historyNavigator.reset()
        historyPreviewImageTask?.cancel()
        editingSessions.disposeForReplacement()
        documentSession.close()
        pauseDrawingStatsTracking()
        closeReferenceImageFloatingPanel()
    }
}
