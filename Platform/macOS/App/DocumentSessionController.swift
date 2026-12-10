import ArtFlexLifecycle
import Combine
import Foundation

/// A document owns its editing/history/recovery services. Only immutable libraries and Metal
/// services are shared; switching tabs never replaces another document's workspace.
@MainActor
final class DocumentSessionController: ObservableObject {
    struct Session: Identifiable {
        let id: UUID
        let model: WorkspaceViewModel
        let bootstrap: AppBootstrap
    }
    struct Recoverable: Identifiable {
        let id: URL
        let name: String
    }
    @Published private(set) var sessions: [Session] = []
    @Published private(set) var activeID: UUID
    @Published private(set) var isTransferring = false
    @Published private(set) var recoverable: [Recoverable] = []
    var onActiveChange: ((WorkspaceViewModel) -> Void)?
    var active: WorkspaceViewModel { sessions.first { $0.id == activeID }!.model }
    private let services: AppBootstrap
    private let documentsRoot: URL
    private var relays: [UUID: AnyCancellable] = [:]
    private var isClosing = false
    private var pendingQuitCompletion: ((Bool) -> Void)?
    private var recoverySources: [UUID: URL] = [:]

    init(bootstrap: AppBootstrap, model: WorkspaceViewModel, recoveryCatalogRoot: URL? = nil) {
        services = bootstrap
        documentsRoot = (recoveryCatalogRoot ?? bootstrap.persistenceController.recoveryProjectURL.deletingLastPathComponent())
            .appendingPathComponent("Documents", isDirectory: true)
        let id = UUID(); activeID = id
        attach(.init(id: id, model: model, bootstrap: bootstrap))
        refreshRecoverable()
    }

    private func attach(_ session: Session) {
        sessions.append(session)
        session.model.createDocumentInNewSession = { [weak self] name, size, dpi, format, colorSpace, profile in
            self?.create(name: name, size: size, dpi: dpi, format: format, colorSpace: colorSpace, simpleProfile: profile)
        }
        session.model.importExchangeInNewSession = { [weak self] opened, url in self?.importExchange(opened, from: url) }
        session.model.openDocumentInNewSession = { [weak self] url in self?.open(url) }
        session.model.recoverDocumentInNewSession = { [weak self] root in
            self?.recover(.init(id: root, name: "恢复画稿"))
        }
        relays[session.id] = session.model.objectWillChange.sink { [weak self] _ in
            // Forward after the model has published its new values, including dirty/title changes.
            Task { @MainActor [weak self] in self?.objectWillChange.send() }
        }
    }

    @discardableResult
    func activate(_ id: UUID) -> Bool {
        guard id != activeID else { return true }
        guard sessions.contains(where: { $0.id == id }), active.prepareForDocumentTabSwitch() else { return false }
        active.isSessionActive = false
        active.pauseDrawingStatsTracking()
        active.closeReferenceImageFloatingPanel()
        activeID = id
        active.isSessionActive = true
        active.projectAccess.refreshRecent()
        onActiveChange?(active)
        return true
    }

    private func makeSession(recoveryRoot: URL? = nil) throws -> Session {
        let id = UUID()
        var state = active.workspaceForNewDocumentSession
        state.document = .stageOneDefault()
        state.document.canvasSize = .init(width: 16, height: 16)
        state.selection = .empty; state.viewport = .stageOneDefault
        let bootstrap = try AppBootstrap(workspaceStore: .init(state: state), metalContext: services.metalContext,
            brushLibraryPersistenceController: services.brushLibraryPersistenceController,
            patternLibraryPersistenceController: services.patternLibraryPersistenceController,
            textureFillLibraryPersistenceController: services.textureFillLibraryPersistenceController,
            blockReferenceModuleLibraryPersistenceController: services.blockReferenceModuleLibraryPersistenceController,
            sharedMetalServices: services.sharedMetalServices,
            libraryServices: services.libraryServices,
            documentFiles: services.documentFiles,
            persistenceRecoveryRootURL: recoveryRoot ?? documentsRoot.appendingPathComponent(id.uuidString, isDirectory: true))
        let model = WorkspaceViewModel(bootstrap: bootstrap)
        bootstrap.drawingStatsController.milestoneHandler = { [weak model] in model?.showDrawingStatsMilestone($0) }
        model.isSessionActive = false
        return .init(id: id, model: model, bootstrap: bootstrap)
    }

    func create(name: String, size: CanvasSize, dpi: Int, format: ArtPixelFormat, colorSpace: ArtColorSpace = .sRGB,
                simpleProfile: SimplePaintingProfile? = nil) {
        guard active.prepareForDocumentTabSwitch(), !isClosing else { return }
        do {
            active.refreshProcessResourceUsage()
            let reservation = try services.metalContext.workingResourceBudget.reserve(
                bytes: size.width * size.height * format.encoding.bytesPerPixel * 2,
                residentBytes: services.metalContext.device.currentAllocatedSize)
            defer { withExtendedLifetime(reservation) {} }
            let session = try makeSession()
            session.model.createNewCanvasDiscardingUnsavedChanges(name: name, canvasSize: size, resolutionDPI: dpi,
                                                                 pixelFormat: format, colorSpace: colorSpace, usesSingleLayer: simpleProfile != nil)
            guard session.model.workspace.document.canvasSize == size else { return }
            active.dismissNewCanvasSheet()
            attach(session)
            if activate(session.id), let simpleProfile { _ = session.model.enterSimplePainting(simpleProfile) }
        } catch { active.presentWorkspaceStatus(kind: .error, message: error.localizedDescription) }
    }

    func open(_ url: URL) {
        if let owner = services.documentFiles.owner(of: url), let existing = sessions.first(where: { $0.model === owner }) {
            _ = activate(existing.id); return
        }
        guard active.prepareForDocumentTabSwitch(), !isClosing else { return }
        do {
            let previousID = activeID
            let session = try makeSession()
            attach(session)
            guard activate(session.id) else { remove(session.id); return }
            session.model.loadProjectForDocumentSession(from: url) { [weak self, id = session.id] status in
                self?.finishUnsuccessfulLoad(id, previousID: previousID, status: status)
            }
        } catch { active.presentWorkspaceStatus(kind: .error, message: error.localizedDescription) }
    }

    private func finishUnsuccessfulLoad(_ id: UUID, previousID: UUID, status: WorkspaceStatus) {
        guard let model = sessions.first(where: { $0.id == id })?.model else { return }
        guard model.prepareForDocumentTabSwitch(), !model.hasUnsavedChanges else {
            model.presentWorkspaceStatus(kind: status.kind, message: "\(status.message)。已保留当前画稿。")
            return
        }
        model.finishDocumentSessionClose()
        remove(id, preferredActiveID: previousID)
        active.presentWorkspaceStatus(kind: status.kind, message: status.message)
    }

    func importExchange(_ opened: OpenProjectResult, from url: URL) {
        guard active.prepareForDocumentTabSwitch(), !isClosing else { return }
        do {
            let session = try makeSession()
            try session.model.applyImportedExchange(opened, sourceURL: url)
            attach(session)
            _ = activate(session.id)
        } catch { active.presentWorkspaceStatus(kind: .error, message: error.localizedDescription) }
    }

    func close(_ id: UUID) {
        guard !isClosing, canCloseDocuments(), activate(id),
              let session = sessions.first(where: { $0.id == id }) else { return }
        isClosing = true
        session.model.confirmCloseOrQuitIfNeeded { [weak self] allowed in
            guard let self else { return }
            self.isClosing = false
            guard allowed else { return }
            do {
                // Keep one empty workspace so the established app shell remains available.
                if self.sessions.count == 1 {
                    let replacement = try self.makeSession()
                    replacement.model.createNewCanvasDiscardingUnsavedChanges(name: "未命名", canvasSize: .stageOneDefault,
                        resolutionDPI: 300, pixelFormat: .rgba8)
                    self.attach(replacement)
                }
                session.model.finishDocumentSessionClose()
                self.remove(id)
            } catch { session.model.presentWorkspaceStatus(kind: .error, message: error.localizedDescription) }
        }
    }

    private func remove(_ id: UUID, preferredActiveID: UUID? = nil) {
        let removesActive = activeID == id
        if removesActive {
            guard let replacement = sessions.first(where: { $0.id == preferredActiveID && $0.id != id })
                    ?? sessions.first(where: { $0.id != id }) else { return }
            activeID = replacement.id
            replacement.model.isSessionActive = true
            replacement.model.projectAccess.refreshRecent()
        }
        sessions.removeAll { $0.id == id }; relays[id] = nil
        recoverySources[id] = nil
        if removesActive { onActiveChange?(active) }
        refreshRecoverable()
    }

    func confirmCloseAll(completion: @escaping (Bool) -> Void) {
        guard !isClosing, canCloseDocuments() else { completion(false); return }
        isClosing = true
        pendingQuitCompletion = completion
        let ids = sessions.map(\.id)
        var approvedVersions: [UUID: DocumentVersion] = [:]

        func next(_ index: Int) {
            guard index < ids.count else {
                let versions = approvedVersions
                self.services.libraryServices.writes.drain { failure in
                    Task { @MainActor in
                        if let failure {
                            self.active.presentWorkspaceStatus(kind: .error, message: "素材库尚未保存，退出已取消：\(failure)")
                            self.finishCloseAll(false)
                            return
                        }
                        guard self.sessions.count == versions.count,
                              self.sessions.allSatisfy({ session in
                                  let model = session.model
                                  return versions[session.id] == model.branchDocumentVersion
                                      && !model.hasPendingBrushEdits
                                      && model.documentPersistenceBlockReason(action: "关闭") == nil
                              }) else {
                            self.active.presentWorkspaceStatus(kind: .info, message: "确认关闭后有画稿发生了变化，请检查画稿后再关闭")
                            self.finishCloseAll(false)
                            return
                        }
                        self.sessions.forEach { $0.model.finishDocumentSessionClose() }
                        self.finishCloseAll(true)
                    }
                }
                return
            }
            let id = ids[index]
            guard self.activate(id) else { self.finishCloseAll(false); return }
            let model = self.active
            model.confirmCloseOrQuitIfNeeded { allowed in
                guard allowed else { self.finishCloseAll(false); return }
                approvedVersions[id] = model.branchDocumentVersion
                next(index + 1)
            }
        }
        next(0)
    }

    private func finishCloseAll(_ allowed: Bool) {
        let completion = pendingQuitCompletion
        pendingQuitCompletion = nil
        isClosing = false
        completion?(allowed)
    }

    private func canCloseDocuments() -> Bool {
        guard !isTransferring else {
            active.presentWorkspaceStatus(kind: .info, message: "正在复制图层，请稍候再关闭")
            return false
        }
        return true
    }

    /// Full structural transfer uses the existing selective import transaction. It never mutates
    /// the source; mismatched canvas/working-space cases are rejected by the shared import policy.
    func copyActiveLayer(to destinationID: UUID) {
        guard !isClosing, !isTransferring, let destination = sessions.first(where: { $0.id == destinationID }),
              destinationID != activeID else { return }
        let source = active
        let selected = source.workspace.document.activeLayerID
        let version = destination.model.branchDocumentVersion
        do {
            let capture = try source.captureForBranch()
            let persistence = WorkspaceUncheckedBox(services.persistenceController)
            isTransferring = true
            Task { [weak self, weak source] in
                let result = await Task.detached(priority: .userInitiated) {
                    Result { try persistence.value.materializeProjectPayload(from: capture.waitUntilReady()) }
                }.value
                guard let self else { return }
                self.isTransferring = false
                do {
                    let payload = try result.get()
                    guard self.sessions.contains(where: { $0.id == destinationID }) else { return }
                    if destination.model.importBranchLayers(payload, selected: [selected], name: "来自 \(payload.package.document.metadata.name)", expectedVersion: version) {
                        source?.presentWorkspaceStatus(kind: .success, message: "已复制图层到 \(destination.model.workspace.document.metadata.name)")
                    } else {
                        source?.presentWorkspaceStatus(kind: .error, message: destination.model.status?.message ?? "图层复制未完成，目标文档保持不变")
                    }
                } catch { source?.presentWorkspaceStatus(kind: .error, message: error.localizedDescription) }
            }
        } catch { source.presentWorkspaceStatus(kind: .error, message: error.localizedDescription) }
    }

    func refreshRecoverable() {
        let roots = RecoveryCatalog.roots(in: documentsRoot.deletingLastPathComponent())
        recoverable = roots.compactMap { root in
            let key = RecoveryCatalog.identity(root)
            guard !sessions.contains(where: { RecoveryCatalog.identity($0.bootstrap.persistenceController.recoveryProjectURL.deletingLastPathComponent()) == key }),
                  !recoverySources.values.contains(where: { RecoveryCatalog.identity($0) == key }) else { return nil }
            let name = RecoveryCatalog.candidates(in: root).lazy.compactMap {
                try? self.services.persistenceController.inspectProject(from: $0, verifyRecoveryTileFiles: true)
                    .workspace.document.metadata.name
            }.first ?? "未完成的画稿"
            return Recoverable(id: root, name: name)
        }
    }

    func recover(_ entry: Recoverable) {
        guard active.prepareForDocumentTabSwitch(), !isClosing else { return }
        do {
            let previousID = activeID
            let session = try makeSession()
            attach(session)
            guard activate(session.id) else { remove(session.id); return }
            session.model.loadRecoveryForDocumentSession(from: entry.id) { [weak self] in
                self?.recoverySources[session.id] = entry.id
                self?.refreshRecoverable()
            } onFailure: { [weak self, id = session.id] status in
                self?.finishUnsuccessfulLoad(id, previousID: previousID, status: status)
            }
        } catch { active.presentWorkspaceStatus(kind: .error, message: error.localizedDescription) }
    }
}
