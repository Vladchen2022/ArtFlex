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
    struct Recoverable: Identifiable, Sendable, Equatable {
        let id: URL
        let name: String
    }
    @Published private(set) var sessions: [Session] = []
    @Published private(set) var activeID: UUID
    @Published private(set) var isTransferring = false
    @Published private(set) var recoverable: [Recoverable] = []
    @Published private(set) var isScanningRecovery = false
    @Published var isRecoveryBrowserPresented = false
    var onActiveChange: ((WorkspaceViewModel) -> Void)?
    var active: WorkspaceViewModel { sessions.first { $0.id == activeID }!.model }
    private let services: AppBootstrap
    private let recoveryRoot: URL
    private let documentsRoot: URL
    private var relays: [UUID: AnyCancellable] = [:]
    private var isClosing = false
    private var pendingQuitCompletion: ((Bool) -> Void)?
    private var recoverySources: [UUID: URL] = [:]
    private var recoveryScan: Task<Void, Never>?
    private var projectOpenRequests = ExternalProjectOpenRequestBuffer()
    private var isDrainingProjectOpenRequests = false
    private var failedProjectOpenNames: [String] = []

    init(bootstrap: AppBootstrap, model: WorkspaceViewModel, recoveryCatalogRoot: URL? = nil) {
        services = bootstrap
        let root = recoveryCatalogRoot ?? bootstrap.persistenceController.recoveryProjectURL.deletingLastPathComponent()
        let recoveryRoot = URL(fileURLWithPath: root.standardizedFileURL.path, isDirectory: true)
        self.recoveryRoot = recoveryRoot
        documentsRoot = recoveryRoot.appendingPathComponent("Documents", isDirectory: true)
        let id = UUID(); activeID = id
        attach(.init(id: id, model: model, bootstrap: bootstrap))
        refreshRecoverable()
    }

    deinit { recoveryScan?.cancel() }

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
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.objectWillChange.send()
                self.drainProjectOpenRequests()
            }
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
            let session = try makeCanvasSession(name: name, size: size, dpi: dpi, format: format,
                                                colorSpace: colorSpace, usesSingleLayer: simpleProfile != nil)
            active.dismissNewCanvasSheet()
            attach(session)
            if activate(session.id), let simpleProfile { _ = session.model.enterSimplePainting(simpleProfile) }
        } catch { active.presentWorkspaceStatus(kind: .error, message: error.localizedDescription) }
    }

    private func makeCanvasSession(
        name: String, size: CanvasSize, dpi: Int, format: ArtPixelFormat,
        colorSpace: ArtColorSpace = .sRGB, usesSingleLayer: Bool = false
    ) throws -> Session {
        let capacity = active.canvasCapacityPolicy.assess(size, pixelFormat: format)
        guard capacity.isSupported else {
            throw CanvasResourceError(message: capacity.rejectionReason ?? "当前画布尺寸超出安全上限")
        }
        active.refreshProcessResourceUsage()
        let layerCount = usesSingleLayer ? 1 : 2
        let reservation = try services.metalContext.workingResourceBudget.reserve(
            bytes: capacity.pixelCount * format.encoding.bytesPerPixel * layerCount,
            residentBytes: services.metalContext.device.currentAllocatedSize)
        defer { withExtendedLifetime(reservation) {} }

        let session = try makeSession()
        let provisionalIdentity = session.model.workspace.document.metadata.drawingStatsID
        session.model.createNewCanvasDiscardingUnsavedChanges(
            name: name, canvasSize: size, resolutionDPI: dpi, pixelFormat: format,
            colorSpace: colorSpace, usesSingleLayer: usesSingleLayer
        )
        guard session.model.workspace.document.metadata.drawingStatsID != provisionalIdentity else {
            throw CanvasResourceError(message: session.model.status?.message ?? "无法新建画布，已保留当前画稿")
        }
        return session
    }

    func open(_ url: URL) {
        enqueueProjectOpens([url])
    }

    func enqueueProjectOpens(_ urls: [URL]) {
        guard projectOpenRequests.append(urls) else { return }
        if let reason = active.documentPersistenceBlockReason(action: "打开工程"), !active.isProjectOpening {
            active.presentWorkspaceStatus(kind: .info, message: "已将工程加入打开队列。\(reason)")
        }
        drainProjectOpenRequests()
    }

    private func drainProjectOpenRequests() {
        guard !isClosing, !isDrainingProjectOpenRequests,
              !sessions.contains(where: { $0.model.isProjectOpening }) else { return }
        isDrainingProjectOpenRequests = true
        defer { isDrainingProjectOpenRequests = false }

        while !projectOpenRequests.urls.isEmpty,
              active.documentPersistenceBlockReason(action: "打开工程") == nil,
              let url = projectOpenRequests.takeNext() {
            beginOpening(url)
            if sessions.contains(where: { $0.model.isProjectOpening }) { return }
        }
        if projectOpenRequests.urls.isEmpty, !failedProjectOpenNames.isEmpty {
            let names = failedProjectOpenNames.prefix(3).joined(separator: "、")
            let more = failedProjectOpenNames.count > 3 ? "等 \(failedProjectOpenNames.count) 个工程" : ""
            failedProjectOpenNames.removeAll()
            active.presentWorkspaceStatus(kind: .error, message: "未能打开 \(names)\(more)")
        }
    }

    private func beginOpening(_ url: URL) {
        if let owner = services.documentFiles.owner(of: url), let existing = sessions.first(where: { $0.model === owner }) {
            _ = activate(existing.id); return
        }
        guard active.prepareForDocumentTabSwitch() else {
            recordQueuedOpenFailure(url)
            return
        }
        do {
            let previousID = activeID
            let session = try makeSession()
            attach(session)
            guard activate(session.id) else {
                remove(session.id)
                recordQueuedOpenFailure(url)
                return
            }
            session.model.loadProjectForDocumentSession(from: url) { [weak self, id = session.id] status in
                if status.kind == .error { self?.recordQueuedOpenFailure(url) }
                self?.finishUnsuccessfulLoad(id, previousID: previousID, status: status)
            }
        } catch {
            recordQueuedOpenFailure(url)
            active.presentWorkspaceStatus(kind: .error, message: error.localizedDescription)
        }
    }

    private func recordQueuedOpenFailure(_ url: URL) {
        if !projectOpenRequests.urls.isEmpty || !failedProjectOpenNames.isEmpty {
            failedProjectOpenNames.append(url.lastPathComponent)
        }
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
            defer { self.drainProjectOpenRequests() }
            guard allowed else { return }
            do {
                // Keep one empty workspace so the established app shell remains available.
                if self.sessions.count == 1 {
                    let replacement = try self.makeCanvasSession(name: "未命名", size: .stageOneDefault,
                                                                 dpi: 300, format: .rgba8)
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
        isClosing = allowed
        completion?(allowed)
        if !allowed { drainProjectOpenRequests() }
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

    func presentRecoveryBrowser() {
        refreshRecoverable()
        isRecoveryBrowserPresented = true
    }

    func refreshRecoverable() {
        recoveryScan?.cancel()
        isScanningRecovery = true
        let recoveryRoot = self.recoveryRoot
        let excluded = recoveryExclusions
        let available = recoverable.filter { !excluded.contains(RecoveryCatalog.identity($0.id)) }
        if available != recoverable { recoverable = available }
        let persistence = WorkspaceUncheckedBox(services.persistenceController)
        let context = ProjectReadContext()
        let worker = Task.detached(priority: .utility) {
            RecoveryCatalog.roots(in: recoveryRoot).compactMap { root -> Recoverable? in
                guard !Task.isCancelled, !excluded.contains(RecoveryCatalog.identity(root)) else { return nil }
                let name = RecoveryCatalog.candidates(in: root).lazy.compactMap {
                    try? persistence.value.inspectProject(from: $0, verifyRecoveryTileFiles: true, context: context)
                        .workspace.document.metadata.name
                }.first ?? "未完成的画稿"
                return Recoverable(id: root, name: name)
            }
        }
        recoveryScan = Task { [weak self] in
            let entries = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                context.cancellation.cancel()
                worker.cancel()
            }
            guard let self, !Task.isCancelled else { return }
            let excluded = self.recoveryExclusions
            let available = entries.filter { !excluded.contains(RecoveryCatalog.identity($0.id)) }
            if available != self.recoverable { self.recoverable = available }
            self.recoveryScan = nil
            self.isScanningRecovery = false
        }
    }

    private var recoveryExclusions: Set<String> {
        let currentRoots = sessions.map { $0.bootstrap.persistenceController.recoveryProjectURL.deletingLastPathComponent() }
        return Set((currentRoots + Array(recoverySources.values)).map(RecoveryCatalog.identity))
    }

    func recover(_ entry: Recoverable) {
        let identity = RecoveryCatalog.identity(entry.id)
        guard !isClosing, !recoverySources.values.contains(where: { RecoveryCatalog.identity($0) == identity }),
              active.prepareForDocumentTabSwitch() else { return }
        do {
            let previousID = activeID
            let session = try makeSession()
            attach(session)
            guard activate(session.id) else { remove(session.id); return }
            recoverySources[session.id] = entry.id
            refreshRecoverable()
            session.model.loadRecoveryForDocumentSession(from: entry.id) { [weak self, id = session.id] status in
                guard let self else { return }
                self.recoverySources[id] = nil
                self.finishUnsuccessfulLoad(id, previousID: previousID, status: status)
                self.refreshRecoverable()
            }
        } catch { active.presentWorkspaceStatus(kind: .error, message: error.localizedDescription) }
    }
}
