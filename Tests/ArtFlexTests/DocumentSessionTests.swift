import AppKit
import Combine
import Foundation
import Testing
@testable import ArtFlex

@MainActor
struct DocumentSessionTests {
    @Test func aClosedTabReleasesTheFileEvenWhileItsViewModelIsRetained() async throws {
        let (documents, root) = try make()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = documents.sessions[0]
        let url = root.appendingPathComponent("reopen.artflex")
        try original.bootstrap.persistenceController.saveProject(to: url)
        documents.open(url)
        for _ in 0..<300 where documents.active.isProjectOpening { try await Task.sleep(for: .milliseconds(10)) }
        let closedID = documents.activeID
        try #require(closedID != original.id)
        let retainedModel = documents.active
        try #require(original.bootstrap.documentFiles.owner(of: url) === retainedModel)

        documents.close(closedID)
        for _ in 0..<300 where documents.sessions.contains(where: { $0.id == closedID }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(original.bootstrap.documentFiles.owner(of: url) == nil)

        documents.open(url)
        for _ in 0..<300 where documents.active.isProjectOpening { try await Task.sleep(for: .milliseconds(10)) }
        #expect(documents.sessions.count == 2)
        #expect(documents.active.documentFileURL == url)
        #expect(documents.active !== retainedModel)
    }

    @Test(arguments: [false, true])
    func recoveryFailureOrCancellationNeverOwnsOrRemovesSource(cancel: Bool) async throws {
        let (documents, root) = try make()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Documents/crashed")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let oldGeneration = source.appendingPathComponent("Autosave-2.artflex")
        let bytes = Data("damaged but irreplaceable recovery evidence".utf8)
        try bytes.write(to: oldGeneration)
        documents.refreshRecoverable()
        let identity = RecoveryCatalog.identity(source)
        for _ in 0..<300 where !documents.recoverable.contains(where: { RecoveryCatalog.identity($0.id) == identity }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(documents.recoverable.contains { RecoveryCatalog.identity($0.id) == RecoveryCatalog.identity(source) })
        let previous = documents.activeID
        documents.recover(.init(id: source, name: "失败恢复"))
        #expect(documents.sessions.last?.bootstrap.persistenceController.recoveryProjectURL.deletingLastPathComponent() != source)
        if cancel { documents.active.cancelProjectOpen() }
        for _ in 0..<300 where documents.sessions.count > 1 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(documents.sessions.count == 1)
        #expect(documents.activeID == previous)
        #expect(try Data(contentsOf: oldGeneration) == bytes)
        for _ in 0..<300 where !documents.recoverable.contains(where: { RecoveryCatalog.identity($0.id) == identity }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(documents.recoverable.contains { RecoveryCatalog.identity($0.id) == identity })
    }

    @Test func recoveryCatalogReportsOlderVersionAndSuppressesDuplicateOpen() async throws {
        let (documents, root) = try make()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Documents/older-version")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let persistence = documents.sessions[0].bootstrap.persistenceController
        var captured = try persistence.captureProjectPayload()
        captured.package.document.metadata.name = "早期完整版本"
        let older = source.appendingPathComponent("Autosave-1.artflex")
        _ = try persistence.writeCapturedProject(captured, to: older, recordsVersionBackup: false)
        try Data([255]).write(to: source.appendingPathComponent("Autosave.artflex"))

        documents.presentRecoveryBrowser()
        #expect(documents.isRecoveryBrowserPresented)
        #expect(documents.isScanningRecovery)
        for _ in 0..<300 where documents.recoverable.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        let entry = try #require(documents.recoverable.first)
        #expect(entry.name == "早期完整版本")
        #expect(!documents.isScanningRecovery)
        documents.recover(entry)
        documents.recover(entry)
        #expect(documents.sessions.count == 2)
        #expect(documents.recoverable.isEmpty)

        for _ in 0..<300 where documents.active.isProjectOpening { try await Task.sleep(for: .milliseconds(10)) }
        #expect(documents.active.workspace.document.metadata.name == "早期完整版本")
        #expect(documents.active.status?.message.contains("已恢复较早的自动保存版本") == true)
        #expect(documents.active.hasUnsavedChanges)
        #expect(FileManager.default.fileExists(atPath: older.path))
    }

    @Test func recoveringCurrentDraftKeepsTheOriginalTabAndRecovery() async throws {
        let (documents, root) = try make()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = documents.sessions[0]
        try original.bootstrap.persistenceController.saveRecoveryProject()
        original.model.recoverAutosavedProject()
        #expect(documents.sessions.count == 2)
        for _ in 0..<300 where documents.active.isProjectOpening { try await Task.sleep(for: .milliseconds(10)) }
        #expect(documents.sessions.first?.id == original.id)
        #expect(documents.activeID != original.id)
        #expect(documents.active.status?.message.contains("已恢复自动保存工程") == true)
        #expect(original.bootstrap.persistenceController.hasRecoveryProject)
    }

    @Test func recoveryCatalogFindsBranchAndOlderGenerationsWithoutFollowingLinks() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let branch = root.appendingPathComponent("Documents/doc/Branches/session/2")
        try FileManager.default.createDirectory(at: branch, withIntermediateDirectories: true)
        try Data([1]).write(to: branch.appendingPathComponent("Autosave-3.artflex"))
        #expect(RecoveryCatalog.roots(in: root).map(RecoveryCatalog.identity) == [RecoveryCatalog.identity(branch)])
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("Documents/linked"),
            withDestinationURL: branch)
        #expect(RecoveryCatalog.roots(in: root).map(RecoveryCatalog.identity) == [RecoveryCatalog.identity(branch)])
    }

    private func make() throws -> (DocumentSessionController, URL) {
        var state = WorkspaceState.stageOneDefault
        state.document.canvasSize = .init(width: 32, height: 32)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let bootstrap = try AppBootstrap(workspaceStore: .init(state: state), persistenceRecoveryRootURL: root)
        let model = WorkspaceViewModel(bootstrap: bootstrap, installsZoomKeyboardMonitor: false)
        return (.init(bootstrap: bootstrap, model: model), root)
    }

    @Test func documentsKeepIndependentHistoryFileIdentityAndRecoveryWithSharedMetal() throws {
        let (documents, root) = try make()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = documents.sessions[0]
        first.model.addLayer()
        let count = first.model.workspace.document.layers.count
        documents.create(name: "第二稿", size: .init(width: 32, height: 32), dpi: 300, format: .rgba8)
        #expect(documents.sessions.count == 2)
        let second = try #require(documents.sessions.last)
        #expect(documents.active === second.model)
        #expect(first.bootstrap.metalContext === second.bootstrap.metalContext)
        #expect(first.bootstrap.sharedMetalServices === second.bootstrap.sharedMetalServices)
        #expect(first.bootstrap.persistenceController.recoveryProjectURL != second.bootstrap.persistenceController.recoveryProjectURL)
        #expect(!first.model.isSessionActive && second.model.isSessionActive)
        second.model.addLayer(); second.model.addLayer(); second.model.undo()
        #expect(first.model.workspace.document.layers.count == count)
        #expect(documents.activate(first.id))
        first.model.undo()
        #expect(first.model.workspace.document.layers.count == count - 1)
        #expect(second.model.workspace.document.layers.count == count)
        #expect(first.model.workspace.document.metadata.drawingStatsID != second.model.workspace.document.metadata.drawingStatsID)
    }

    @Test func closingActiveTabPublishesAValidActiveDocument() throws {
        let (documents, root) = try make()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = documents.activeID
        documents.create(name: "第二稿", size: .init(width: 32, height: 32), dpi: 300, format: .rgba8)
        let second = documents.activeID
        documents.sessions[1].bootstrap.filePanelService.confirmForTesting = { reply in reply(.alertSecondButtonReturn) }
        var activeIsPresent: [Bool] = []
        let observation = documents.$sessions.dropFirst().sink { sessions in
            activeIsPresent.append(sessions.contains { $0.id == documents.activeID })
        }
        withExtendedLifetime(observation) { documents.close(second) }
        #expect(activeIsPresent == [true])
        #expect(documents.activeID == first)
    }

    @Test func newDocumentValidatesCapacityAndOnlyPublishesAnActualCanvas() throws {
        let (documents, root) = try make()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = documents.sessions[0]
        original.model.addLayer()
        let originalDocument = original.model.workspace.document

        documents.create(name: "尺寸越界", size: .init(width: Int.max, height: 2), dpi: 300, format: .rgba8)
        #expect(documents.sessions.count == 1)
        #expect(documents.active === original.model)
        #expect(original.model.status?.kind == .error)

        let size = CanvasSize(width: 16, height: 16)
        documents.create(name: "精度和色域不匹配", size: size, dpi: 300, format: .rgba8, colorSpace: .extendedSRGB)
        #expect(documents.sessions.count == 1)
        #expect(documents.active === original.model)
        #expect(original.model.status?.message.contains("16F") == true)
        #expect(original.model.workspace.document == originalDocument)

        documents.create(name: "确实创建的小画稿", size: size, dpi: 300, format: .rgba8)
        #expect(documents.sessions.count == 2)
        #expect(documents.active.workspace.document.metadata.name == "确实创建的小画稿")
        #expect(documents.active.workspace.document.canvasSize == size)
        #expect(original.model.workspace.document == originalDocument)
    }

    @Test func documentsUseOneLiveLibraryAndUndoCannotRewindOtherDocumentsEdits() throws {
        let (documents, root) = try make()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = documents.sessions[0]
        documents.create(name: "第二稿", size: .init(width: 32, height: 32), dpi: 300, format: .rgba8)
        let second = documents.sessions[1]
        #expect(first.bootstrap.libraryServices === second.bootstrap.libraryServices)
        let oldDocument = first.bootstrap.workspaceStore.state
        let preset = BrushPreset(id: "shared", name: "跨文档画笔", brush: .stageOneDefault, isBuiltIn: false, slotIndex: 0)
        first.bootstrap.workspaceStore.updateBrushLibrary { $0.presets.append(preset); $0.selectedPresetID = preset.id }
        #expect(second.model.workspace.brushLibrary.presets.contains(preset))
        #expect(second.model.workspace.brushLibrary.selectedPresetID != preset.id)
        second.bootstrap.workspaceStore.updateBrushLibrary { $0.presets.removeAll { $0.id == preset.id } }
        first.bootstrap.workspaceStore.replaceState(oldDocument)
        #expect(!first.bootstrap.workspaceStore.state.brushLibrary.presets.contains(preset))
        second.bootstrap.workspaceStore.updateBrushLibrary { $0.presets.append(preset) }
        first.bootstrap.workspaceStore.replaceState(oldDocument)
        #expect(first.bootstrap.workspaceStore.state.brushLibrary.presets.contains(preset))
    }

    @Test func quitWaitsForSharedWritesAndRejectsUnresolvedFailure() async throws {
        let (documents, root) = try make()
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = documents.sessions[0].bootstrap.libraryServices.writes
        queue.enqueue(key: "failure") { throw CocoaError(.fileWriteNoPermission) } onError: { _ in }
        var result: Bool?
        documents.confirmCloseAll { result = $0 }
        #expect(result == nil)
        for _ in 0..<100 where result == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(result == false)
        queue.enqueue(key: "failure") {} onError: { _ in }
        result = nil
        documents.confirmCloseAll { result = $0 }
        for _ in 0..<100 where result == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(result == true)
    }

    @Test func saveAsRejectsAnotherOpenDocumentAndAliasesWithoutChangingEither() async throws {
        let (documents, root) = try make()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let first = documents.sessions[0]
        let url = root.appendingPathComponent("owned.artflex")
        first.bootstrap.filePanelService.selectURLsForTesting = { _, reply in reply([url]) }
        first.model.addLayer()
        #expect(first.model.saveProject())
        for _ in 0..<500 where first.model.isProjectSaving { try await Task.sleep(for: .milliseconds(10)) }
        let saved = try Data(contentsOf: url)
        documents.create(name: "第二稿", size: .init(width: 32, height: 32), dpi: 300, format: .rgba8)
        let second = documents.sessions[1]
        let alias = root.appendingPathComponent("hardlink.artflex")
        try FileManager.default.linkItem(at: url, to: alias)
        second.bootstrap.filePanelService.selectURLsForTesting = { _, reply in reply([alias]) }
        var accepted: Bool?
        _ = second.model.saveProject(asNewFile: true) { accepted = $0 }
        #expect(accepted == false)
        #expect(second.model.documentFileURL == nil)
        #expect(try Data(contentsOf: url) == saved)
        #expect(second.model.status?.message.contains("另一个文档") == true)
        documents.open(alias)
        #expect(documents.active === first.model)
        #expect(documents.sessions.count == 2)
    }

    @Test func processLedgerIncludesHistoryFromInactiveDocuments() throws {
        let (documents, root) = try make()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = documents.sessions[0]
        try first.bootstrap.historyController.captureCheckpoint()
        let firstHistory = first.bootstrap.historyController.residentByteCount
        #expect(firstHistory > 0)
        documents.create(name: "第二稿", size: .init(width: 32, height: 32), dpi: 300, format: .rgba8)
        let second = documents.sessions[1]
        let ledger = first.bootstrap.metalContext.resourceLedger
        let before = ledger.refresh()
        try second.bootstrap.historyController.captureCheckpoint()
        let secondHistory = second.bootstrap.historyController.residentByteCount
        #expect(secondHistory > 0)
        #expect(ledger.refresh() >= before + secondHistory)
        #expect(ledger.refresh(excluding: second.model) >= firstHistory)
    }

    @Test func switchingWithPendingAdjustmentIsRejectedAndDoesNotHideDraft() async throws {
        let (documents, root) = try make()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = documents.activeID
        documents.create(name: "第二稿", size: .init(width: 32, height: 32), dpi: 300, format: .rgba8)
        let current = documents.activeID
        documents.active.beginEditableLayer(documents.active.workspace.document.activeLayerID)
        try await documents.active.waitForDocumentPreparation()
        #expect(documents.active.editableLayerDraft != nil)
        #expect(!documents.activate(first))
        #expect(documents.activeID == current)
        #expect(documents.active.editableLayerDraft != nil)
        documents.active.editableLayerDraft = nil
        #expect(documents.activate(first))
    }

    @Test(arguments: [false, true])
    func failedOrCancelledOpenReturnsToPreviousDocumentWithoutAnEmptyTab(cancel: Bool) async throws {
        let (documents, root) = try make()
        defer { try? FileManager.default.removeItem(at: root) }
        documents.create(name: "保留的画稿", size: .init(width: 32, height: 32), dpi: 300, format: .rgba8)
        let previous = documents.activeID
        documents.active.addLayer()
        let layers = documents.active.workspace.document.layers
        documents.open(root.appendingPathComponent("missing.artflex"))
        #expect(documents.sessions.count == 3)
        if cancel { documents.active.cancelProjectOpen() }
        for _ in 0..<300 where documents.sessions.count == 3 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(documents.sessions.count == 2)
        #expect(documents.activeID == previous)
        #expect(documents.active.workspace.document.layers == layers)
        #expect(documents.active.hasUnsavedChanges)
        #expect(documents.active.status?.kind == (cancel ? .info : .error))
        if cancel { #expect(documents.active.status?.message.contains("已取消") == true) }
    }

    @Test(arguments: [false, true])
    func interruptedOpenKeepsEditsMadeInProvisionalDocument(cancel: Bool) async throws {
        let (documents, root) = try make()
        defer { try? FileManager.default.removeItem(at: root) }
        documents.open(root.appendingPathComponent("missing.artflex"))
        let provisional = documents.active
        #expect(provisional.isProjectOpening)
        provisional.addLayer()
        let layers = provisional.workspace.document.layers
        #expect(provisional.hasUnsavedChanges)
        if cancel { provisional.cancelProjectOpen() }
        for _ in 0..<300 where provisional.isProjectOpening { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!provisional.isProjectOpening)
        #expect(documents.sessions.count == 2)
        #expect(documents.active === provisional)
        #expect(provisional.workspace.document.layers == layers)
        #expect(provisional.hasUnsavedChanges)
        #expect(provisional.status?.message.contains(cancel ? "已取消" : "画布发生变化") == true)
    }

    @Test func finderOpenBatchSurvivesColdLaunchAnUnreadableFileAndAnAlias() async throws {
        let (documents, root) = try make()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = documents.sessions[0]
        original.model.addLayer()
        let layerIDs = original.model.workspace.document.layers.map(\.id)
        let alpha = root.appendingPathComponent("alpha.artflex")
        let missing = root.appendingPathComponent("missing.artflex")
        let beta = root.appendingPathComponent("beta.artflex")
        try original.bootstrap.persistenceController.saveProject(to: alpha)
        try original.bootstrap.persistenceController.saveProject(to: beta)
        let alias = root.appendingPathComponent("alias.artflex")
        try FileManager.default.linkItem(at: alpha, to: alias)

        let delegate = ArtFlexApplicationDelegate()
        delegate.documents = documents
        delegate.application(NSApplication.shared, open: [alpha, missing, alias])
        delegate.receiveExternalProjectOpenURL(beta)
        #expect(documents.sessions.count == 1)

        delegate.canvasDidBecomeReady(viewModel: original.model)
        for _ in 0..<500 where documents.active.documentFileURL != beta ||
            documents.active.status?.message.contains("missing.artflex") != true {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(documents.sessions.count == 3)
        #expect(documents.sessions.compactMap { $0.model.documentFileURL?.lastPathComponent } == ["alpha.artflex", "beta.artflex"])
        #expect(documents.active.documentFileURL == beta)
        #expect(documents.active.status?.message.contains("missing.artflex") == true)
        #expect(original.model.workspace.document.layers.map(\.id) == layerIDs)
        #expect(original.model.hasUnsavedChanges)
    }

    @Test func queuedProjectOpensResumeWhenAFilePanelCloses() async throws {
        let (documents, root) = try make()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = documents.sessions[0]
        let project = root.appendingPathComponent("waiting.artflex")
        try original.bootstrap.persistenceController.saveProject(to: project)
        var closePanel: (([URL]?) -> Void)?
        original.bootstrap.filePanelService.selectURLsForTesting = { _, complete in closePanel = complete }
        original.model.openProject()
        let finish = try #require(closePanel)

        documents.enqueueProjectOpens([project])
        #expect(documents.sessions.count == 1)
        #expect(original.model.status?.message.contains("打开队列") == true)
        finish(nil)
        for _ in 0..<300 where documents.active.documentFileURL != project {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(documents.sessions.count == 2)
        #expect(documents.active.documentFileURL == project)
    }

    @Test func mainWindowCloseUsesTheQuitDecisionAndCancellationLeavesDrawingActive() async throws {
        let (documents, root) = try make()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = documents.sessions[0]
        original.model.addLayer()
        let mainWindow = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        mainWindow.identifier = NSUserInterfaceItemIdentifier("main")
        let panel = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        panel.identifier = NSUserInterfaceItemIdentifier("ReferenceImageFloatingPanel")
        let delegate = ArtFlexApplicationDelegate()
        delegate.documents = documents
        delegate.viewModel = original.model
        let app = NSApplication.shared
        var requests = 0
        var decisions: [Bool] = []
        delegate.requestApplicationTermination = { [weak delegate] window in
            requests += 1
            #expect(window === mainWindow)
            #expect(delegate?.applicationShouldTerminate(app) == .terminateLater)
        }
        delegate.terminationReplyHandler = { _, allowed in decisions.append(allowed) }
        var prompts = 0
        original.bootstrap.filePanelService.confirmForTesting = { reply in
            prompts += 1
            reply(.alertThirdButtonReturn)
        }
        var closePanel: (([URL]?) -> Void)?
        original.bootstrap.filePanelService.selectURLsForTesting = { _, complete in closePanel = complete }
        original.model.openProject()
        let finishPanel = try #require(closePanel)

        #expect(delegate.windowShouldClose(panel))
        #expect(!delegate.windowShouldClose(mainWindow))
        for _ in 0..<100 where decisions.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(decisions == [false])
        #expect(prompts == 0)
        #expect(original.model.isSessionActive)
        finishPanel(nil)

        #expect(!delegate.windowShouldClose(mainWindow))
        #expect(!delegate.windowShouldClose(mainWindow))
        for _ in 0..<100 where decisions.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(decisions == [false, false])
        #expect(requests == 2)
        #expect(prompts == 1)
        #expect(original.model.isSessionActive)
        #expect(original.model.hasUnsavedChanges)

        let oldCount = original.model.workspace.document.layers.count
        original.model.addLayer()
        #expect(original.model.workspace.document.layers.count == oldCount + 1)
        original.bootstrap.filePanelService.confirmForTesting = { $0(.alertSecondButtonReturn) }
        #expect(!delegate.windowShouldClose(mainWindow))
        for _ in 0..<100 where decisions.count < 3 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(decisions == [false, false, true])
        #expect(requests == 3)
        #expect(!original.model.isSessionActive)
    }

    @Test func layerTransferPreservesSourceAndSupportsDestinationUndo() async throws {
        let (documents, root) = try make()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = documents.sessions[0]
        let before = first.model.workspace.document.layers
        documents.create(name: "第二稿", size: .init(width: 32, height: 32), dpi: 300, format: .rgba8)
        let second = documents.sessions[1]
        let sourceBefore = second.model.workspace.document.layers
        documents.copyActiveLayer(to: first.id)
        #expect(documents.isTransferring)
        var allowed: Bool?
        documents.confirmCloseAll { allowed = $0 }
        #expect(allowed == false)
        documents.close(first.id)
        #expect(documents.sessions.count == 2)
        #expect(documents.activeID == second.id)
        for _ in 0..<500 where documents.isTransferring { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!documents.isTransferring)
        #expect(second.model.workspace.document.layers == sourceBefore)
        #expect(first.model.workspace.document.layers.count == before.count + 2)
        first.model.undo()
        #expect(first.model.workspace.document.layers == before)
    }
    @Test func quitChecksEveryDocumentAndCancellationKeepsBothEditable() throws {
        let (documents, root) = try make()
        defer { try? FileManager.default.removeItem(at: root) }
        documents.active.addLayer()
        documents.create(name: "第二稿", size: .init(width: 32, height: 32), dpi: 300, format: .rgba8)
        var firstPrompt = false, secondPrompt = false
        documents.sessions[0].bootstrap.filePanelService.confirmForTesting = { reply in firstPrompt = true; reply(.alertSecondButtonReturn) }
        documents.sessions[1].bootstrap.filePanelService.confirmForTesting = { reply in secondPrompt = true; reply(.alertThirdButtonReturn) }
        var allowed: Bool?
        documents.confirmCloseAll { allowed = $0 }
        #expect(firstPrompt && secondPrompt)
        #expect(allowed == false)
        #expect(documents.sessions.count == 2)
        #expect(documents.sessions.allSatisfy { $0.model.hasUnsavedChanges })
    }

    @Test func quitConfirmationPreventsNewLayerTransfers() throws {
        let (documents, root) = try make()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = documents.sessions[0]
        documents.create(name: "第二稿", size: .init(width: 32, height: 32), dpi: 300, format: .rgba8)
        let second = documents.sessions[1]
        var reply: ((NSApplication.ModalResponse) -> Void)?
        second.bootstrap.filePanelService.confirmForTesting = { reply = $0 }
        var allowed: Bool?
        documents.confirmCloseAll { allowed = $0 }
        #expect(documents.activeID == second.id)
        #expect(allowed == nil)
        let respond = try #require(reply)
        documents.copyActiveLayer(to: first.id)
        #expect(!documents.isTransferring)
        respond(.alertThirdButtonReturn)
        #expect(allowed == false)
        #expect(documents.sessions.count == 2)
    }

    @Test func quitKeepsEditsCommittedWhileWaitingForSharedLibraryWrites() async throws {
        let (documents, root) = try make()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = documents.active
        #expect(!model.hasUnsavedChanges)
        var allowed: Bool?
        documents.confirmCloseAll { allowed = $0 }
        #expect(allowed == nil)
        model.addLayer()
        #expect(model.hasUnsavedChanges)
        for _ in 0..<100 where allowed == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(allowed == false)
        #expect(model.isSessionActive)
        #expect(model.hasUnsavedChanges)
    }

    @Test func quitKeepsLiveStrokeStartedWhileWaitingForSharedLibraryWrites() async throws {
        let (documents, root) = try make()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = documents.active
        var allowed: Bool?
        documents.confirmCloseAll { allowed = $0 }
        #expect(allowed == nil)
        let version = model.branchDocumentVersion
        model.beginStrokeIfNeeded()
        model.applyStroke(samples: [
            .init(location: .init(x: 4, y: 4), pressure: 1),
            .init(location: .init(x: 10, y: 10), pressure: 1)
        ])
        #expect(model.hasPendingBrushEdits)
        #expect(model.branchDocumentVersion == version)

        for _ in 0..<100 where allowed == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(allowed == false)
        #expect(model.isSessionActive)
        #expect(model.hasPendingBrushEdits)
        model.endStroke()
    }

    @Test func smallerDestinationRetainsOutsidePixelsAndLargerRestoresThem() throws {
        var state = WorkspaceState.stageOneDefault
        state.document.canvasSize = .init(width: 32, height: 16)
        let snapshot = LayerTextureSnapshot(width: 32, height: 16, bytesPerRow: 128, pixelData: Data(repeating: 123, count: 32 * 16 * 4))
        let payload = ProjectArchivePayload(package: .fromWorkspace(state,
            layerSnapshots: state.document.paintLayers.map { .init(layerID: $0.id, texture: snapshot) }), referenceImages: [])
        let id = state.document.activeLayerID
        let small = try LayerImportCanvasAdapter.adapt(payload, included: [id], to: .init(width: 16, height: 8))
        #expect(small.package.document.cropRetention?.tiles.isEmpty == false)
        _ = try small.package.document.cropRetention?.validated(for: small.package.document)
        let large = try LayerImportCanvasAdapter.adapt(small, included: [id], to: state.document.canvasSize)
        #expect(large.package.layerSnapshots.first?.texture == snapshot)
        #expect(large.package.document.cropRetention?.tiles.isEmpty == true)
    }

}
