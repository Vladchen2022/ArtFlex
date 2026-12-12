import AppKit
import Foundation
import ImageIO
import Testing
@testable import ArtFlex

@Suite(.serialized)
@MainActor
struct FileWorkflowSafetyTests {
    @Test func retainedServicesAndLateSavePanelCannotKeepAnEditorAlive() throws {
        weak var editor: WorkspaceViewModel?
        var finish: (([URL]?) -> Void)?
        var outcomes: [Bool] = []
        let (root, services) = try autoreleasepool { () throws -> (URL, [AnyObject]) in
            let h = try FileWorkflowHarness()
            let model = h.viewModel
            editor = model
            h.bootstrap.filePanelService.selectURLsForTesting = { _, completion in finish = completion }
            let accepted = model.saveProject(asNewFile: true) { outcomes.append($0) }
            #expect(accepted && outcomes.isEmpty)
            // Simulate views, tasks and a file panel outliving their document tab.
            return (h.root, [
                model.documentSession, model.historyNavigator, model.composites, model.thumbnails,
                model.snapshots, model.rasterJobs, model.rasterExport, model.patternImport, model.libraries
            ])
        }
        defer { try? FileManager.default.removeItem(at: root) }
        try withExtendedLifetime(services) {
            #expect(editor == nil)
            let destination = root.appendingPathComponent("closed.artflex")
            let resolve = try #require(finish)
            resolve([destination])
            #expect(outcomes == [false])
            #expect(!FileManager.default.fileExists(atPath: destination.path))
        }
    }

    @Test func closedImportSheetCannotReceiveFilesFromEarlierPanel() throws {
        let h = try FileWorkflowHarness()
        defer { h.cleanUp() }
        var finish: (([URL]?) -> Void)?
        h.bootstrap.filePanelService.selectURLsForTesting = { _, completion in finish = completion }
        let sheet = h.viewModel.patternImport
        sheet.presentPatternImportSheet()
        sheet.appendPatternImportFilesFromPanel()
        sheet.dismissPatternImportSheet()
        sheet.presentPatternImportSheet()
        let resolve = try #require(finish)
        resolve([h.root.appendingPathComponent("late.png")])
        #expect(sheet.patternImportSheetState.selectedFileURLs.isEmpty)
        #expect(sheet.isPatternImportSheetPresented)
    }

    @Test func destinationChosenAfterCanvasChangeDoesNotOverwriteExport() throws {
        let h = try FileWorkflowHarness()
        defer { h.cleanUp() }
        var finish: (([URL]?) -> Void)?
        h.bootstrap.filePanelService.selectURLsForTesting = { _, completion in finish = completion }
        let url = h.root.appendingPathComponent("untouched.png")
        let previous = Data([12, 34])
        try previous.write(to: url)
        h.viewModel.presentRasterExportSheet()
        h.viewModel.rasterExport.exportRaster(options: .init())
        let resolve = try #require(finish)
        h.viewModel.addLayer()
        resolve([url])
        #expect(!h.viewModel.isRasterExporting)
        #expect(h.viewModel.rasterExport.rasterExportError != nil)
        #expect(try Data(contentsOf: url) == previous)
        h.viewModel.rasterExport.dismissRasterExportSheet()
    }

    @Test func externalReplacementCannotBeOverwrittenAndSaveAsRemainsAvailable() async throws {
        let h = try FileWorkflowHarness()
        defer { h.cleanUp() }
        let url = h.root.appendingPathComponent("external.artflex")
        h.makeDirty(); h.select(url)
        #expect(h.viewModel.saveProject())
        try await h.waitUntil { !h.viewModel.isProjectSaving }
        let external = Data("external replacement must survive".utf8)
        try external.write(to: url, options: .atomic)
        h.viewModel.addLayer()
        var accepted: Bool?
        #expect(h.viewModel.saveProject { accepted = $0 })
        try await h.waitUntil { accepted != nil }
        #expect(accepted == false)
        #expect(h.viewModel.hasUnsavedChanges)
        #expect(try Data(contentsOf: url) == external)
        #expect(h.viewModel.status?.message.contains("磁盘上的工程已改变") == true)
        let copy = h.root.appendingPathComponent("safe-copy.artflex")
        h.select(copy)
        accepted = nil
        #expect(h.viewModel.saveProject(asNewFile: true) { accepted = $0 })
        try await h.waitUntil { accepted != nil }
        #expect(accepted == true)
        #expect(try Data(contentsOf: url) == external)
        #expect(h.viewModel.documentFileURL == copy)
    }

    @Test func compatibleCopyReadsInV2AndKeepsTheEditedDocumentDirty() async throws {
        let h = try FileWorkflowHarness(size: .init(width: 2048, height: 2048))
        defer { h.cleanUp() }
        let project = h.root.appendingPathComponent("original.artflex")
        let copy = h.root.appendingPathComponent("legacy.artflex")
        h.makeDirty()
        h.select(project)
        #expect(h.viewModel.saveProject())
        try await h.waitUntil { !h.viewModel.isProjectSaving }
        #expect(ProjectTileDatabase.recognizes(project))
        let saved = try Data(contentsOf: project)
        h.viewModel.addLayer()
        h.select(copy)
        var done: Bool?
        #expect(h.viewModel.exportCompatibleProjectCopy { done = $0 })
        try await h.waitUntil { done != nil }
        #expect(done == true)
        #expect(h.viewModel.documentFileURL == project)
        #expect(h.viewModel.hasUnsavedChanges)
        #expect(try Data(contentsOf: project) == saved)
        let payload = try ProjectArchiveFlatContainer().withExtractedPackage(from: copy, limits: .standard) {
            try ProjectArchiveV2Reader().read(from: $0)
        }
        #expect(payload.package.document.layers == h.viewModel.workspace.document.layers)
        #expect(payload.package.layerSnapshots == (try h.bootstrap.persistenceController.captureProjectPayload()).package.layerSnapshots)
    }

    @Test func savedDocumentUndoRegistersUnsavedContentAndRequestsConfirmation() async throws {
        let h = try FileWorkflowHarness()
        defer { h.cleanUp() }
        h.makeDirty()
        h.select(h.root.appendingPathComponent("undo-save-point.artflex"))
        #expect(h.viewModel.saveProject())
        try await h.waitUntil { !h.viewModel.isProjectSaving }
        #expect(!h.viewModel.hasUnsavedChanges)
        let version = h.viewModel.canvasContentRevision
        h.viewModel.undo()
        #expect(h.viewModel.hasUnsavedChanges)
        #expect(h.viewModel.canvasContentRevision > version)
        var prompted = false
        h.bootstrap.filePanelService.confirmForTesting = { reply in
            prompted = true
            reply(.alertThirdButtonReturn)
        }
        var allowed: Bool?
        h.viewModel.confirmCloseOrQuitIfNeeded { allowed = $0 }
        #expect(prompted)
        #expect(allowed == false)
    }

    @Test func undoDuringSaveCannotAcceptTheOlderVersionAsCurrent() async throws {
        let h = try FileWorkflowHarness()
        defer { h.cleanUp() }
        h.makeDirty()
        h.select(h.root.appendingPathComponent("undo-during-save.artflex"))
        var saved: Bool?
        #expect(h.viewModel.saveProject { saved = $0 })
        h.viewModel.undo()
        try await h.waitUntil { saved != nil }
        #expect(saved == false)
        #expect(h.viewModel.hasUnsavedChanges)
        let opened = try h.bootstrap.persistenceController.openProject(from: h.root.appendingPathComponent("undo-during-save.artflex"))
        #expect(opened.workspace.document.layer(opened.workspace.document.activeLayerID)?.opacity == 0.8)
        #expect(h.viewModel.workspace.document.layer(h.viewModel.workspace.document.activeLayerID)?.opacity == 1)
    }

    @Test func redoToSavedPointClearsDirtyButNewBranchRemainsDirty() async throws {
        let h = try FileWorkflowHarness()
        defer { h.cleanUp() }
        h.makeDirty()
        h.select(h.root.appendingPathComponent("saved-point.artflex"))
        #expect(h.viewModel.saveProject())
        try await h.waitUntil { !h.viewModel.isProjectSaving }
        h.viewModel.undo()
        let undoneRevision = h.viewModel.canvasContentRevision
        #expect(h.viewModel.hasUnsavedChanges)
        h.viewModel.redo()
        #expect(!h.viewModel.hasUnsavedChanges)
        #expect(h.viewModel.canvasContentRevision > undoneRevision)
        h.viewModel.undo()
        h.viewModel.setActiveLayerOpacity(0.6)
        #expect(h.viewModel.hasUnsavedChanges)
        h.viewModel.redo()
        #expect(h.viewModel.hasUnsavedChanges)
        #expect(h.viewModel.workspace.document.layer(h.viewModel.workspace.document.activeLayerID)?.opacity == 0.6)
    }

    @Test func olderSaveCompletionStillRecordsItsHistorySavePoint() async throws {
        let h = try FileWorkflowHarness()
        defer { h.cleanUp() }
        h.makeDirty()
        h.select(h.root.appendingPathComponent("older-save-point.artflex"))
        #expect(h.viewModel.saveProject())
        h.viewModel.setActiveLayerOpacity(0.4)
        try await h.waitUntil { !h.viewModel.isProjectSaving }
        #expect(h.viewModel.hasUnsavedChanges)
        h.viewModel.undo()
        #expect(h.viewModel.workspace.document.layer(h.viewModel.workspace.document.activeLayerID)?.opacity == 0.8)
        #expect(!h.viewModel.hasUnsavedChanges)
    }

    @Test func discardConfirmationCannotDropEditsMadeWhilePromptWasOpen() throws {
        let h = try FileWorkflowHarness()
        defer { h.cleanUp() }
        h.makeDirty()
        var respond: ((NSApplication.ModalResponse) -> Void)?
        h.bootstrap.filePanelService.confirmForTesting = { respond = $0 }
        var allowed: Bool?
        h.viewModel.confirmCloseOrQuitIfNeeded { allowed = $0 }
        h.viewModel.setActiveLayerOpacity(0.25)
        respond?(.alertSecondButtonReturn)
        #expect(allowed == false)
        #expect(h.viewModel.hasUnsavedChanges)
        let document = h.viewModel.workspace.document
        #expect(document.layer(document.activeLayerID)?.opacity == 0.25)
    }

    @Test func rejectedGPUCapturePreservesExistingArchiveAndDirtyState() async throws {
        let h = try FileWorkflowHarness()
        defer { h.cleanUp() }
        h.makeDirty()
        let output = h.root.appendingPathComponent("original-safe.artflex")
        h.select(output)
        #expect(h.viewModel.saveProject())
        try await h.waitUntil { !h.viewModel.isProjectSaving }
        let before = try Data(contentsOf: output)
        h.viewModel.setActiveLayerOpacity(0.3)
        h.bootstrap.textureSerializer.debugRejectsDeferredCloneCompletion = true
        var responses: [Bool] = []
        #expect(h.viewModel.saveProject { responses.append($0) })
        try await h.waitUntil { !responses.isEmpty }
        #expect(responses == [false])
        #expect(h.viewModel.hasUnsavedChanges)
        #expect(h.viewModel.status?.kind == .error)
        #expect(try Data(contentsOf: output) == before)
        h.bootstrap.textureSerializer.debugRejectsDeferredCloneCompletion = false
        #expect(h.viewModel.saveProject())
        try await h.waitUntil { !h.viewModel.isProjectSaving }
        #expect(!h.viewModel.hasUnsavedChanges)
        #expect(try Data(contentsOf: output) != before)
    }

    @Test func cropRecoveryKeepsAcceptedCanvasWhileTextureGestureWaits() async throws {
        for crop in [true, false] {
            let h = try FileWorkflowHarness()
            defer { h.cleanUp() }
            h.makeDirty()
            if crop {
                h.viewModel.selectTool(.canvasCrop)
                h.viewModel.beginCanvasCrop(at: .init(x: 1, y: 1), handleRadius: 1)
                h.viewModel.endCanvasCrop(at: .init(x: 6, y: 6))
            } else {
                h.viewModel.selectTool(.textureFill)
                _ = h.viewModel.handleSelectionMouseDown(at: .init(x: 1, y: 1), modifiers: [])
                h.viewModel.updateSelection(to: .init(x: 6, y: 1))
            }
            h.viewModel.debugPerformRecoveryAutosaveNowForTests()
            if crop {
                #expect(h.viewModel.debugRecoveryAutosaveWriteInFlight)
                try await h.waitUntil { !h.viewModel.debugRecoveryAutosaveWriteInFlight }
                let recovery = try h.bootstrap.persistenceController.openProject(from: h.bootstrap.persistenceController.recoveryProjectURL)
                #expect(recovery.workspace.document.canvasSize == .init(width: 8, height: 8))
                #expect(h.viewModel.canvasCropState.bounds != nil)
            } else {
                #expect(!h.viewModel.debugRecoveryAutosaveWriteInFlight)
                #expect(h.viewModel.debugRecoveryAutosaveIsScheduled)
            }
            var saved: Bool?
            #expect(!h.viewModel.saveProject { saved = $0 })
            #expect(saved == false)
            #expect(h.viewModel.hasUnsavedChanges)
            if crop { h.viewModel.cancelCanvasCrop() }
            h.viewModel.selectTool(.brush)
            let output = h.root.appendingPathComponent("after-cancel.artflex")
            h.select(output)
            saved = nil
            #expect(h.viewModel.saveProject { saved = $0 })
            try await h.waitUntil { saved != nil }
            #expect(saved == true)
        }
    }

    @Test func editsDuringSaveRemainDirtyAndArchiveKeepsCapturedRevision() async throws {
        let h = try FileWorkflowHarness()
        defer { h.cleanUp() }
        h.makeDirty()
        let output = h.root.appendingPathComponent("captured-revision.artflex")
        h.select(output)
        var results: [Bool] = []
        #expect(h.viewModel.saveProject { results.append($0) })
        h.viewModel.setActiveLayerOpacity(0.3)
        try await h.waitUntil { !results.isEmpty }
        #expect(results == [false])
        #expect(h.viewModel.hasUnsavedChanges)
        let saved = try h.bootstrap.persistenceController.openProject(from: output)
        #expect(saved.workspace.document.layer(saved.workspace.document.activeLayerID)?.opacity == 0.8)
        #expect(h.viewModel.workspace.document.layer(h.viewModel.workspace.document.activeLayerID)?.opacity == 0.3)
        // Toolbar saves have no callback, but must still update name and dirty state.
        #expect(h.viewModel.saveProject())
        try await h.waitUntil { !h.viewModel.isProjectSaving }
        #expect(!h.viewModel.hasUnsavedChanges)
    }

    @Test func cancelledQuitCanRetryAndOnlyTerminatesAfterSuccessfulSave() async throws {
        let h = try FileWorkflowHarness()
        defer { h.cleanUp() }
        h.makeDirty()
        // This test isolates quit confirmation, not the intentional busy-recovery
        // rejection. Drain the scheduled recovery before yielding to the other
        // GPU suites, whose main-actor work can exceed the 30-second idle delay.
        h.viewModel.debugPerformRecoveryAutosaveNowForTests()
        try await h.waitUntil { !h.viewModel.debugRecoveryAutosaveWriteInFlight }
        let delegate = ArtFlexApplicationDelegate()
        delegate.viewModel = h.viewModel
        var approved = false
        var prompts = 0
        delegate.terminationReplyHandler = { _, allowed in approved = allowed }
        h.bootstrap.filePanelService.confirmForTesting = { reply in
            prompts += 1
            reply(.alertThirdButtonReturn)
        }
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateLater)
        try await h.waitUntil { prompts == 1 }
        try #require(prompts == 1)
        #expect(!approved && h.viewModel.hasUnsavedChanges)
        let output = h.root.appendingPathComponent("approved-quit.artflex")
        h.select(output)
        h.bootstrap.filePanelService.confirmForTesting = { $0(.alertFirstButtonReturn) }
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateLater)
        try await h.waitUntil { approved }
        #expect(!h.viewModel.hasUnsavedChanges)
        #expect(try h.bootstrap.persistenceController.openProject(from: output).workspace.document.canvasSize.width == 8)
    }

    @Test func appQuitRepliesOnceToDeferredTermination() async throws {
        let h = try FileWorkflowHarness()
        defer { h.cleanUp() }
        let delegate = ArtFlexApplicationDelegate()
        delegate.viewModel = h.viewModel
        var approvedCount = 0
        delegate.terminationReplyHandler = { _, allowed in if allowed { approvedCount += 1 } }
        let app = NSApplication.shared
        #expect(delegate.applicationShouldTerminate(app) == .terminateLater)
        #expect(delegate.applicationShouldTerminate(app) == .terminateLater)
        try await h.waitUntil { approvedCount > 0 }
        #expect(approvedCount == 1)
        #expect(delegate.applicationShouldTerminate(app) == .terminateNow)
    }

    @Test func temporaryHistoryPreviewCannotReplaceTheRecoveryProject() async throws {
        func recoveryContents(_ url: URL) throws -> [String: Data] {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { throw CocoaError(.fileNoSuchFile) }
            if !isDirectory.boolValue { return ["": try Data(contentsOf: url)] }
            let files = try #require(FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey]))
            var contents: [String: Data] = [:]
            for case let file as URL in files where try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                contents[String(file.path.dropFirst(url.path.count))] = try Data(contentsOf: file)
            }
            return contents
        }
        let h = try FileWorkflowHarness()
        defer { h.cleanUp() }
        h.viewModel.addLayer()
        let realLayerCount = h.viewModel.workspace.document.layers.count
        h.viewModel.debugPerformRecoveryAutosaveNowForTests()
        try await h.waitUntil { !h.viewModel.debugRecoveryAutosaveWriteInFlight }
        let recovery = h.bootstrap.persistenceController.recoveryProjectURL
        let realBackup = try recoveryContents(recovery)
        h.viewModel.prepareVisibleHistoryPresentation()
        h.viewModel.previewVisibleHistory(toAppliedEntryCount: 0)
        #expect(h.viewModel.workspace.document.layers.count == realLayerCount - 1)
        h.viewModel.debugPerformRecoveryAutosaveNowForTests()
        try await h.waitUntil { !h.viewModel.debugRecoveryAutosaveWriteInFlight }
        #expect(try recoveryContents(recovery) == realBackup)
        #expect(!h.viewModel.debugRecoveryAutosaveIsScheduled)
        #expect(try h.bootstrap.persistenceController.openProject(from: recovery).workspace.document.layers.count == realLayerCount)
        h.viewModel.cancelVisibleHistoryPreview()
        #expect(h.viewModel.workspace.document.layers.count == realLayerCount)
        #expect(h.viewModel.debugRecoveryAutosaveIsScheduled)
        h.viewModel.debugPerformRecoveryAutosaveNowForTests()
        try await h.waitUntil { !h.viewModel.debugRecoveryAutosaveWriteInFlight }
        #expect(try h.bootstrap.persistenceController.openProject(from: recovery).workspace.document.layers.count == realLayerCount)
    }

    @Test func manualSaveWaitsForHistoryPreviewToBeAppliedOrCancelled() async throws {
        let h = try FileWorkflowHarness()
        defer { h.cleanUp() }
        h.viewModel.addLayer()
        h.viewModel.prepareVisibleHistoryPresentation()
        h.viewModel.previewVisibleHistory(toAppliedEntryCount: 0)
        let output = h.root.appendingPathComponent("chosen-history.artflex")
        h.select(output)
        var completed: Bool?
        let accepted = h.viewModel.saveProject { completed = $0 }
        try await h.waitUntil { completed != nil }
        #expect(!accepted && completed == false)
        #expect(!FileManager.default.fileExists(atPath: output.path))
        #expect(h.viewModel.visibleHistoryPreviewTargetCount == 0)
        h.viewModel.applyVisibleHistoryPreview()
        completed = nil
        #expect(h.viewModel.saveProject { completed = $0 })
        try await h.waitUntil { completed != nil }
        #expect(completed == true)
        #expect(try h.bootstrap.persistenceController.openProject(from: output).workspace.document.layers.count == h.viewModel.workspace.document.layers.count)
    }

    @Test func recoveryFrozenBeforeHistoryPreviewStillInstallsTheAcceptedCanvas() async throws {
        let h = try FileWorkflowHarness()
        defer { h.cleanUp() }
        h.viewModel.addLayer()
        let originalCount = h.viewModel.workspace.document.layers.count
        h.viewModel.debugPerformRecoveryAutosaveNowForTests()
        #expect(h.viewModel.debugRecoveryAutosaveWriteInFlight)
        h.viewModel.prepareVisibleHistoryPresentation()
        h.viewModel.previewVisibleHistory(toAppliedEntryCount: 0)
        try await h.waitUntil { !h.viewModel.debugRecoveryAutosaveWriteInFlight }
        #expect(h.viewModel.workspace.document.layers.count == originalCount - 1)
        let recovery = h.bootstrap.persistenceController.recoveryProjectURL
        #expect(try h.bootstrap.persistenceController.openProject(from: recovery).workspace.document.layers.count == originalCount)
        h.viewModel.cancelVisibleHistoryPreview()
    }

    @Test func appliedHistoryStateCanBecomeTheNextRecoveryPoint() async throws {
        let h = try FileWorkflowHarness()
        defer { h.cleanUp() }
        h.viewModel.addLayer()
        h.viewModel.prepareVisibleHistoryPresentation()
        h.viewModel.previewVisibleHistory(toAppliedEntryCount: 0)
        h.viewModel.debugExpireRecoveryAutosaveDeadlineForTests()
        h.viewModel.debugPerformRecoveryAutosaveNowForTests()
        #expect(!h.viewModel.debugRecoveryAutosaveWriteInFlight)
        #expect(!h.viewModel.debugRecoveryAutosaveIsScheduled)
        #expect(!h.bootstrap.persistenceController.hasRecoveryProject)
        h.viewModel.applyVisibleHistoryPreview()
        #expect(h.viewModel.debugRecoveryAutosaveIsScheduled)
        h.viewModel.debugPerformRecoveryAutosaveNowForTests()
        try await h.waitUntil { !h.viewModel.debugRecoveryAutosaveWriteInFlight }
        #expect(h.bootstrap.persistenceController.hasRecoveryProject)
        #expect(try h.bootstrap.persistenceController.openProject(from: h.bootstrap.persistenceController.recoveryProjectURL).workspace.document.layers == h.viewModel.workspace.document.layers)
    }

    @Test func onlyOneFileDialogAndOneCompletionAreAllowed() {
        _ = NSApplication.shared
        let service = FilePanelService()
        var pending: (([URL]?) -> Void)?
        var presentations = 0
        service.selectURLsForTesting = { _, finish in presentations += 1; pending = finish }
        var responses: [URL?] = []
        service.presentProjectSavePanel(defaultName: "first") { responses.append($0) }
        #expect(service.isPresentingDialog)
        service.presentProjectOpenPanel { responses.append($0) }
        #expect(presentations == 1)
        #expect(responses.count == 1 && responses[0] == nil)
        let url = URL(fileURLWithPath: "/tmp/first.artflex")
        pending?([url])
        pending?(nil)
        #expect(responses.count == 2 && responses[1] == url)
        #expect(!service.isPresentingDialog)
    }

    @Test func multipleImageSelectionAndCancellationPreserveTheirMeaning() {
        _ = NSApplication.shared
        let service = FilePanelService()
        let urls = [URL(fileURLWithPath: "/tmp/one.png"), URL(fileURLWithPath: "/tmp/two.png")]
        service.selectURLsForTesting = { panel, finish in
            #expect((panel as? NSOpenPanel)?.allowsMultipleSelection == true)
            finish(urls)
        }
        var selected: [URL]?
        service.presentImageOpenPanelURLs(allowsMultipleSelection: true) { selected = $0 }
        #expect(selected == urls)
        service.selectURLsForTesting = { _, finish in finish(nil) }
        service.presentImageOpenPanelURLs { selected = $0 }
        #expect(selected == nil)
    }

    @Test func confirmationReleasesDialogBeforeStartingSavePanel() {
        _ = NSApplication.shared
        let service = FilePanelService()
        service.confirmForTesting = { finish in finish(.alertFirstButtonReturn) }
        var didPresentSave = false
        service.selectURLsForTesting = { _, finish in didPresentSave = true; finish(nil) }
        service.presentUnsavedChangesConfirmation(message: "test", detail: "test") { _ in
            #expect(!service.isPresentingDialog)
            service.presentProjectSavePanel(defaultName: "test") { _ in }
        }
        #expect(didPresentSave)
        #expect(!service.isPresentingDialog)
    }

    @Test func thumbnailIsBoundedAndMalformedDataIsRejected() throws {
        let context = try #require(CGContext(data: nil, width: 1200, height: 300, bitsPerComponent: 8,
            bytesPerRow: 4800, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 1200, height: 300))
        let image = try #require(context.makeImage())
        let data = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        let thumbnail = try #require(FilePanelService.projectThumbnail(from: data))
        #expect(thumbnail.width == 256)
        #expect(thumbnail.height == 64)
        #expect(FilePanelService.projectThumbnail(from: Data("invalid".utf8)) == nil)
    }

    @Test func cancelledSaveKeepsNameDirtyStateAndAllowsRetry() throws {
        let h = try FileWorkflowHarness()
        defer { h.cleanUp() }
        h.makeDirty()
        h.bootstrap.filePanelService.selectURLsForTesting = { _, finish in finish(nil) }
        var result: Bool?
        h.viewModel.saveProject { result = $0 }
        #expect(result == false)
        #expect(h.viewModel.workspace.document.metadata.name == "original")
        #expect(h.viewModel.hasUnsavedChanges)
        #expect(!h.viewModel.isProjectSaving)
        #expect(!h.bootstrap.filePanelService.isPresentingDialog)
    }

    @Test func saveFailureKeepsOriginalNameAndRetrySucceeds() async throws {
        let h = try FileWorkflowHarness()
        defer { h.cleanUp() }
        h.makeDirty()
        let blocker = h.root.appendingPathComponent("not-a-directory")
        try Data([1]).write(to: blocker)
        h.select(blocker.appendingPathComponent("failed.artflex"))
        var saved: Bool?
        h.viewModel.saveProject { saved = $0 }
        try await h.waitUntil { saved != nil }
        #expect(saved == false)
        #expect(h.viewModel.workspace.document.metadata.name == "original")
        #expect(h.viewModel.hasUnsavedChanges)
        let output = h.root.appendingPathComponent("retry.artflex")
        h.select(output)
        saved = nil
        h.viewModel.saveProject { saved = $0 }
        try await h.waitUntil { saved != nil }
        #expect(saved == true)
        #expect(!h.viewModel.hasUnsavedChanges)
        #expect(h.viewModel.workspace.document.metadata.name == "retry")
        #expect(try h.bootstrap.persistenceController.openProject(from: output).workspace.document.canvasSize.width == 8)
    }

    @Test func choosingSavePositionBlocksDuplicateSaveAndNewDocument() throws {
        let h = try FileWorkflowHarness()
        defer { h.cleanUp() }
        h.makeDirty()
        var pending: (([URL]?) -> Void)?
        h.bootstrap.filePanelService.selectURLsForTesting = { _, finish in pending = finish }
        #expect(h.viewModel.saveProject())
        #expect(!h.viewModel.saveProject())
        h.viewModel.createNewCanvasDiscardingUnsavedChanges(name: "must-not-replace", canvasSize: .init(width: 16, height: 16), resolutionDPI: 72)
        #expect(h.viewModel.workspace.document.metadata.name == "original")
        var allowed: Bool?
        h.viewModel.confirmCloseOrQuitIfNeeded { allowed = $0 }
        #expect(allowed == false)
        pending?(nil)
        #expect(!h.bootstrap.filePanelService.isPresentingDialog)
    }

    @Test func newDocumentWaitsForConfirmedSaveToFinish() async throws {
        let h = try FileWorkflowHarness()
        defer { h.cleanUp() }
        h.makeDirty()
        let output = h.root.appendingPathComponent("saved-before-new.artflex")
        h.select(output)
        h.bootstrap.filePanelService.confirmForTesting = { $0(.alertFirstButtonReturn) }
        h.viewModel.createNewCanvas(name: "new-document", canvasSize: .init(width: 16, height: 16), resolutionDPI: 72)
        #expect(h.viewModel.workspace.document.metadata.name == "original")
        #expect(h.viewModel.isProjectSaving)
        try await h.waitUntil { !h.viewModel.isProjectSaving }
        #expect(h.viewModel.workspace.document.metadata.name == "new-document")
        #expect(h.viewModel.workspace.document.canvasSize.width == 16)
        #expect(try h.bootstrap.persistenceController.openProject(from: output).workspace.document.canvasSize.width == 8)
    }

    @Test func cancelledSaveBeforeOpenKeepsOriginalDocument() throws {
        let h = try FileWorkflowHarness()
        defer { h.cleanUp() }
        h.makeDirty()
        h.bootstrap.filePanelService.confirmForTesting = { $0(.alertFirstButtonReturn) }
        h.bootstrap.filePanelService.selectURLsForTesting = { _, finish in finish(nil) }
        h.viewModel.openProject(from: h.root.appendingPathComponent("another.artflex"), isRecovery: false)
        #expect(!h.viewModel.isProjectOpening)
        #expect(h.viewModel.workspace.document.metadata.name == "original")
        #expect(h.viewModel.hasUnsavedChanges)
    }

    @Test func closeWaitsForWriteAndEditsDuringWritePreventClose() async throws {
        let h = try FileWorkflowHarness()
        defer { h.cleanUp() }
        h.makeDirty()
        h.select(h.root.appendingPathComponent("before-close.artflex"))
        h.bootstrap.filePanelService.confirmForTesting = { $0(.alertFirstButtonReturn) }
        var allowed: Bool?
        h.viewModel.confirmCloseOrQuitIfNeeded { allowed = $0 }
        #expect(allowed == nil)
        #expect(h.viewModel.isProjectSaving)
        h.viewModel.setActiveLayerOpacity(0.5)
        try await h.waitUntil { allowed != nil }
        #expect(allowed == false)
        #expect(h.viewModel.hasUnsavedChanges)
        let activeID = h.viewModel.workspace.document.activeLayerID
        #expect(h.viewModel.workspace.document.layers.first { $0.id == activeID }?.opacity == 0.5)
    }

    @Test func invalidProjectNeverReplacesCurrentDocument() async throws {
        let h = try FileWorkflowHarness()
        defer { h.cleanUp() }
        let input = h.root.appendingPathComponent("corrupt.artflex")
        try Data("not an archive".utf8).write(to: input)
        h.makeDirty()
        h.bootstrap.filePanelService.confirmForTesting = { $0(.alertSecondButtonReturn) }
        h.viewModel.openProject(from: input, isRecovery: false)
        try await h.waitUntil { !h.viewModel.isProjectOpening }
        #expect(h.viewModel.workspace.document.metadata.name == "original")
        #expect(h.viewModel.hasUnsavedChanges)
    }

    @Test func cancelledNewAndCloseNeverDiscardDirtyDocument() throws {
        let h = try FileWorkflowHarness()
        defer { h.cleanUp() }
        h.makeDirty()
        h.bootstrap.filePanelService.confirmForTesting = { $0(.alertThirdButtonReturn) }
        h.viewModel.createNewCanvas(name: "cancelled", canvasSize: .init(width: 16, height: 16), resolutionDPI: 72)
        var allowed: Bool?
        h.viewModel.confirmCloseOrQuitIfNeeded { allowed = $0 }
        #expect(allowed == false)
        #expect(h.viewModel.workspace.document.metadata.name == "original")
        #expect(h.viewModel.hasUnsavedChanges)
    }

    @Test func failedSaveBeforeNewDocumentDoesNotReplaceIt() async throws {
        let h = try FileWorkflowHarness()
        defer { h.cleanUp() }
        h.makeDirty()
        let blocker = h.root.appendingPathComponent("file")
        try Data([1]).write(to: blocker)
        h.select(blocker.appendingPathComponent("failed.artflex"))
        h.bootstrap.filePanelService.confirmForTesting = { $0(.alertFirstButtonReturn) }
        h.viewModel.createNewCanvas(name: "must-not-create", canvasSize: .init(width: 16, height: 16), resolutionDPI: 72)
        try await h.waitUntil { !h.viewModel.isProjectSaving }
        #expect(h.viewModel.workspace.document.metadata.name == "original")
        #expect(h.viewModel.hasUnsavedChanges)
    }

    @Test func successfulSaveAllowsCloseOnlyAfterArchiveExists() async throws {
        let h = try FileWorkflowHarness()
        defer { h.cleanUp() }
        h.makeDirty()
        let output = h.root.appendingPathComponent("before-close.artflex")
        h.select(output)
        h.bootstrap.filePanelService.confirmForTesting = { $0(.alertFirstButtonReturn) }
        var allowed: Bool?
        h.viewModel.confirmCloseOrQuitIfNeeded { allowed = $0 }
        #expect(allowed == nil)
        try await h.waitUntil { allowed != nil }
        #expect(allowed == true)
        #expect(try h.bootstrap.persistenceController.openProject(from: output).workspace.document.canvasSize.width == 8)
    }

    @Test func editsWhileOpeningKeepCurrentDocumentInsteadOfReplacingIt() async throws {
        let h = try FileWorkflowHarness()
        defer { h.cleanUp() }
        let input = h.root.appendingPathComponent("another.artflex")
        try h.bootstrap.persistenceController.saveProject(to: input)
        h.viewModel.openProject(from: input, isRecovery: false)
        #expect(h.viewModel.isProjectOpening)
        h.viewModel.setActiveLayerOpacity(0.4)
        try await h.waitUntil { !h.viewModel.isProjectOpening }
        #expect(h.viewModel.workspace.document.metadata.name == "original")
        #expect(h.viewModel.hasUnsavedChanges)
        #expect(h.viewModel.status?.message.contains("保留当前工程") == true)
    }

    @Test func reschedulingRecoveryDoesNotInvalidateAnUnchangedSave() async throws {
        let h = try FileWorkflowHarness()
        defer { h.cleanUp() }
        h.makeDirty()
        h.select(h.root.appendingPathComponent("unchanged.artflex"))
        var saved: Bool?
        h.viewModel.saveProject { saved = $0 }
        h.viewModel.applicationDidResignActiveForPersistence()
        try await h.waitUntil { saved != nil }
        #expect(saved == true)
        #expect(!h.viewModel.hasUnsavedChanges)
    }
}

@MainActor
private struct FileWorkflowHarness {
    let bootstrap: AppBootstrap
    let viewModel: WorkspaceViewModel
    let root: URL

    init(size: CanvasSize = .init(width: 8, height: 8)) throws {
        _ = NSApplication.shared
        let metal = try #require(MetalDeviceContext())
        let store = WorkspaceStore()
        store.updateDocument { document in
            document.metadata.name = "original"
            document.canvasSize = size
        }
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ArtFlex-FileWorkflow-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        bootstrap = try AppBootstrap(workspaceStore: store, metalContext: metal, layerSurfaceStore: StageOneLayerSurfaceStore(),
            persistenceRecoveryRootURL: root.appendingPathComponent("Recovery"))
        viewModel = WorkspaceViewModel(bootstrap: bootstrap, installsZoomKeyboardMonitor: false)
    }

    func makeDirty() { viewModel.setActiveLayerOpacity(0.8) }
    func select(_ url: URL) { bootstrap.filePanelService.selectURLsForTesting = { _, finish in finish([url]) } }
    func cleanUp() { try? FileManager.default.removeItem(at: root) }
    func waitUntil(_ predicate: () -> Bool) async throws {
        for _ in 0..<500 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(predicate(), "File operation timed out")
    }
}
