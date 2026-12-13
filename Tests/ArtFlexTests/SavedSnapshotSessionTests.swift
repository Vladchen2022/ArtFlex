import ArtFlexLifecycle
import Foundation
import Metal
import Testing
@testable import ArtFlex

struct SavedSnapshotSessionTests {
    @Test(arguments: [ArtPixelFormat.rgba8, .rgba16Float]) @MainActor
    func cropPreservesOriginalSnapshotAcrossSaveRecoveryAndApplication(format: ArtPixelFormat) async throws {
        let originalSize = CanvasSize(width: 64, height: 32)
        let croppedSize = CanvasSize(width: 32, height: 32)
        let harness = try SavedSnapshotHarness(canvasSize: originalSize,
            colorStandard: format == .rgba16Float ? .highPrecision : .stageOneDefault)
        let vm = harness.viewModel
        let projectURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).artflex")
        defer {
            try? FileManager.default.removeItem(at: projectURL)
            try? FileManager.default.removeItem(at: harness.recoveryRootURL)
        }

        vm.setSelectedColor(.black)
        vm.fillAtPoint(.init(x: 4, y: 4))
        vm.selectTool(.rectangleSelection)
        vm.beginSelection(kind: .rectangle, at: .init(x: 0, y: 0), modifiers: [])
        vm.commitSelection(at: .init(x: 32, y: 16), modifiers: [])
        vm.setSelectedColor(.init(red: 1, green: 0, blue: 0, alpha: 1))
        vm.fillSelectionContents()
        vm.clearSelection()
        vm.handleSnapshotSavePrimaryAction()
        let original = try #require(vm.savedSnapshots.first)
        vm.selectTool(.canvasCrop)
        vm.beginCanvasCrop(at: .init(x: 16, y: 0), handleRadius: 1)
        vm.endCanvasCrop(at: .init(x: 48, y: 32))
        vm.applyCanvasCrop()
        try await vm.waitForDocumentPreparation()
        try #require(vm.workspace.document.canvasSize == croppedSize)
        vm.handleSnapshotSavePrimaryAction()

        vm.debugPerformRecoveryAutosaveNowForTests()
        for _ in 0..<500 where vm.debugRecoveryAutosaveWriteInFlight {
            try await Task.sleep(for: .milliseconds(10))
        }
        let persistence = harness.bootstrap.persistenceController
        try #require(vm.hasRecoveryProject, "\(vm.status?.message ?? "")")
        let recovered = try persistence.openProject(from: persistence.recoveryProjectURL)
        #expect(recovered.savedSnapshots.first?.pixels == original.snapshot)
        #expect(recovered.savedSnapshots.map(\.descriptor.canvasSize) == [originalSize, croppedSize])
        harness.bootstrap.filePanelService.selectURLsForTesting = { _, finish in finish([projectURL]) }
        var saved: Bool?
        try #require(vm.saveProject { saved = $0 })
        for _ in 0..<500 where saved == nil { try await Task.sleep(for: .milliseconds(10)) }
        try #require(saved == true, "\(vm.status?.message ?? "")")

        let opened = try persistence.openProject(from: projectURL)
        #expect(opened.workspace.document.canvasSize == croppedSize)
        #expect(opened.savedSnapshots.map(\.descriptor.canvasSize) == [originalSize, croppedSize])
        #expect(opened.savedSnapshots.first?.pixels == original.snapshot)
        let inspection = try persistence.inspectProject(from: projectURL)
        #expect(inspection.savedSnapshotByteCounts == opened.savedSnapshots.map { $0.pixels.pixelData.count })
        vm.openProject(from: projectURL, isRecovery: false)
        for _ in 0..<500 where vm.isProjectOpening { try await Task.sleep(for: .milliseconds(10)) }
        #expect(vm.status?.kind == .success)
        #expect(vm.savedSnapshots.first?.id == original.id)
        vm.openSnapshotCompare()
        vm.assignSavedSnapshot(original.id, to: .topLeading)
        vm.selectSavedSnapshotForCompare(original.id)
        #expect(vm.snapshotCompareSession?.assignedSnapshotID(for: .topLeading) == original.id)
        let layerCount = vm.workspace.document.layers.count
        vm.applySelectedSavedSnapshotToMainCanvas()
        try #require(vm.workspace.document.layers.count == layerCount + 1)
        #expect(try harness.samplePixel(in: vm, x: 16, y: 16).alpha > 0.99)
        #expect(try harness.samplePixel(in: vm, x: 16, y: 0).alpha == 0)
        #expect(try harness.samplePixel(in: vm, x: 6, y: 10).red > 0.98)
        #expect(try harness.samplePixel(in: vm, x: 6, y: 20).red < 0.02)
        vm.undo()
        #expect(vm.workspace.document.layers.count == layerCount)
        #expect(vm.savedSnapshots.first?.snapshot == original.snapshot)
    }

    @Test
    func continuedEditingCannotPostponeAnExpiredRecoveryRetry() {
        let now = ContinuousClock().now
        let retry = now.advanced(by: .seconds(7))
        let actual = resolvedRecoveryAutosaveDeadline(
            now: now, delay: .seconds(30),
            forcedDeadline: now.advanced(by: .seconds(-1)), scheduledDeadline: retry
        )
        #expect(actual == retry)
    }

    @Test
    @MainActor
    func editsDuringRecoveryWriteKeepTheCompletedRecoveryPoint() async throws {
        let harness = try SavedSnapshotHarness(canvasSize: .init(width: 32, height: 32))
        defer { try? FileManager.default.removeItem(at: harness.recoveryRootURL) }
        harness.viewModel.fillAtPoint(.init(x: 4, y: 4))
        let capturedName = harness.viewModel.workspace.document.metadata.name
        harness.viewModel.debugRecoveryAutosaveBeforeInstall = {
            // A completed write may be older than the newest edit without being invalid.
            harness.viewModel.debugRecoveryAutosaveBeforeInstall = nil
            harness.viewModel.setSelectedColor(RGBAColor(red: 1, green: 0, blue: 0, alpha: 1))
            harness.viewModel.fillAtPoint(.init(x: 8, y: 8))
        }
        harness.viewModel.debugPerformRecoveryAutosaveNowForTests()
        for _ in 0..<500 where harness.viewModel.debugRecoveryAutosaveWriteInFlight {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(harness.viewModel.hasRecoveryProject)
        #expect(harness.viewModel.hasUnsavedChanges)
        let restored = try harness.bootstrap.persistenceController.inspectProject(
            from: harness.bootstrap.persistenceController.recoveryProjectURL
        )
        #expect(restored.workspace.document.metadata.name == capturedName)
    }

    @Test
    @MainActor
    func discardedRecoveryCannotBeReinstalledByAnOlderWrite() async throws {
        let harness = try SavedSnapshotHarness(canvasSize: .init(width: 32, height: 32))
        defer { try? FileManager.default.removeItem(at: harness.recoveryRootURL) }
        harness.viewModel.fillAtPoint(.init(x: 4, y: 4))
        harness.viewModel.debugRecoveryAutosaveBeforeInstall = {
            harness.viewModel.debugRecoveryAutosaveBeforeInstall = nil
            harness.viewModel.discardAutosavedProject()
        }
        harness.viewModel.debugPerformRecoveryAutosaveNowForTests()
        for _ in 0..<500 where harness.viewModel.debugRecoveryAutosaveWriteInFlight {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!harness.viewModel.hasRecoveryProject)
        #expect(!harness.bootstrap.persistenceController.hasRecoveryProject)
    }

    @Test
    @MainActor
    func replacingDocumentCannotInstallRecoveryFromThePreviousDocument() async throws {
        let harness = try SavedSnapshotHarness(canvasSize: .init(width: 32, height: 32))
        defer { try? FileManager.default.removeItem(at: harness.recoveryRootURL) }
        harness.viewModel.fillAtPoint(.init(x: 4, y: 4))
        harness.viewModel.debugRecoveryAutosaveBeforeInstall = {
            harness.viewModel.debugRecoveryAutosaveBeforeInstall = nil
            harness.viewModel.createNewCanvasDiscardingUnsavedChanges(
                name: "另一工程", canvasSize: .init(width: 24, height: 24), resolutionDPI: 72
            )
        }
        harness.viewModel.debugPerformRecoveryAutosaveNowForTests()
        for _ in 0..<500 where harness.viewModel.debugRecoveryAutosaveWriteInFlight {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(harness.viewModel.workspace.document.metadata.name == "另一工程")
        #expect(!harness.bootstrap.persistenceController.hasRecoveryProject)
    }

    @Test
    func nonProductionAppBundlesUseProcessIsolatedPersistenceWhileProductionStaysCompatible() throws {
        let temporaryRoot = URL(fileURLWithPath: "/tmp/ArtFlex-Isolation-Policy", isDirectory: true)
        #expect(AppPersistenceIsolationPolicy.isolatedRootURL(
            bundleIdentifier: "com.vladchen.artflex",
            temporaryDirectory: temporaryRoot,
            processIdentifier: 100
        ) == nil)
        #expect(AppPersistenceIsolationPolicy.isolatedRootURL(
            bundleIdentifier: "com.vladchen.artflex.debug",
            temporaryDirectory: temporaryRoot,
            processIdentifier: 100
        ) == nil)

        let first = try #require(AppPersistenceIsolationPolicy.isolatedRootURL(
            bundleIdentifier: "com.artflex.ui-test",
            temporaryDirectory: temporaryRoot,
            processIdentifier: 100
        ))
        let second = try #require(AppPersistenceIsolationPolicy.isolatedRootURL(
            bundleIdentifier: "com.artflex.ui-test",
            temporaryDirectory: temporaryRoot,
            processIdentifier: 101
        ))
        #expect(first != second)
        #expect(first.path.contains("com.artflex.ui-test/Process-100/ApplicationSupport/ArtFlex"))
        #expect(second.path.contains("com.artflex.ui-test/Process-101/ApplicationSupport/ArtFlex"))
        #expect(!first.path.hasPrefix(NSHomeDirectory() + "/Library/Application Support/ArtFlex"))
    }

    @Test
    func expiredRecoveryDeadlineSchedulesARetryInTheFuture() {
        let clock = ContinuousClock()
        let now = clock.now
        let expired = now.advanced(by: .seconds(-1))

        let deadline = resolvedRecoveryAutosaveDeadline(
            now: now,
            delay: .seconds(15),
            forcedDeadline: expired
        )

        #expect(deadline > now)
    }

    @Test
    @MainActor
    func resigningActiveWritesDirtyCanvasRecoveryWithoutWaitingForNormalDelay() async throws {
        let harness = try SavedSnapshotHarness(canvasSize: .init(width: 32, height: 32))
        defer {
            try? FileManager.default.removeItem(at: harness.recoveryRootURL)
        }
        harness.viewModel.fillAtPoint(.init(x: 4, y: 4))
        #expect(harness.viewModel.hasUnsavedChanges)

        harness.viewModel.applicationDidResignActiveForPersistence()
        for _ in 0..<300 where !harness.viewModel.hasRecoveryProject {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(harness.viewModel.hasRecoveryProject)
        #expect(
            try harness.bootstrap.persistenceController.inspectProject(
                from: harness.bootstrap.persistenceController.recoveryProjectURL
            ).workspace.document.canvasSize == .init(width: 32, height: 32)
        )
    }

    @Test
    @MainActor
    func defaultBootstrapUsesTemporaryPersistenceRootUnderSwiftTestingCLI() throws {
        guard let metalContext = MetalDeviceContext() else {
            Issue.record("Metal unavailable")
            return
        }
        let bootstrap = try AppBootstrap(
            workspaceStore: WorkspaceStore(),
            metalContext: metalContext,
            layerSurfaceStore: StageOneLayerSurfaceStore()
        )
        let recoveryURL = bootstrap.persistenceController.recoveryProjectURL
        let isolatedTestRoot = recoveryURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        defer {
            if isolatedTestRoot.lastPathComponent.hasPrefix("ArtFlexTests-") {
                try? FileManager.default.removeItem(at: isolatedTestRoot)
            }
        }

        #expect(isolatedTestRoot.lastPathComponent.hasPrefix("ArtFlexTests-"))
        #expect(!recoveryURL.path.hasPrefix(NSHomeDirectory() + "/Library/Application Support/"))
    }

    @Test
    @MainActor
    func requestedSnapshotSaveRunsAsynchronouslyAndIgnoresRepeatedClicks() async throws {
        let harness = try SavedSnapshotHarness()

        harness.viewModel.requestSnapshotSavePrimaryAction()
        #expect(harness.viewModel.isSavingSnapshot)
        harness.viewModel.requestSnapshotSavePrimaryAction()

        for _ in 0..<200 where harness.viewModel.savedSnapshotCount == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(harness.viewModel.isSavingSnapshot == false)
        #expect(harness.viewModel.savedSnapshotCount == 1)
    }

    @Test
    @MainActor
    func clearingSnapshotsCancelsPendingSaveWithoutLateWriteback() async throws {
        let harness = try SavedSnapshotHarness()

        harness.viewModel.requestSnapshotSavePrimaryAction()
        #expect(harness.viewModel.isSavingSnapshot)

        harness.viewModel.clearSavedSnapshots()
        #expect(harness.viewModel.isSavingSnapshot == false)

        try await Task.sleep(for: .milliseconds(150))
        #expect(harness.viewModel.savedSnapshotCount == 0)
    }

    @Test
    @MainActor
    func savedSnapshotLargePreviewIsPreparedOnlyAfterSlotAssignment() async throws {
        let harness = try SavedSnapshotHarness()

        harness.viewModel.handleSnapshotSavePrimaryAction()
        let snapshotID = try #require(harness.viewModel.savedSnapshots.first?.id)
        #expect(harness.viewModel.savedSnapshots.first?.previewImage == nil)

        harness.viewModel.openSnapshotCompare()
        #expect(harness.viewModel.savedSnapshots.first?.previewImage == nil)
        harness.viewModel.assignSavedSnapshot(snapshotID, to: .topLeading)

        for _ in 0..<200 where harness.viewModel.savedSnapshots.first?.previewImage == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(harness.viewModel.savedSnapshots.first?.previewImage != nil)
    }

    @Test
    @MainActor
    func requestedSnapshotComparePreparesCompositeOffMainActor() async throws {
        let harness = try SavedSnapshotHarness()
        harness.viewModel.handleSnapshotSavePrimaryAction()

        harness.viewModel.requestOpenSnapshotCompare()
        #expect(harness.viewModel.isPreparingSnapshotCompare)
        #expect(harness.viewModel.snapshotCompareSession == nil)

        for _ in 0..<200 where harness.viewModel.snapshotCompareSession == nil {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(harness.viewModel.isPreparingSnapshotCompare == false)
        #expect(harness.viewModel.snapshotCompareSession != nil)
    }

    @Test
    @MainActor
    func savingSnapshotsCapsAtSixAndOpensCompareOnTheNextAction() throws {
        let harness = try SavedSnapshotHarness()

        for _ in 0..<6 {
            harness.viewModel.handleSnapshotSavePrimaryAction()
        }

        #expect(harness.viewModel.savedSnapshotCount == 6)
        #expect(harness.viewModel.snapshotCompareSession == nil)

        harness.viewModel.handleSnapshotSavePrimaryAction()
        #expect(harness.viewModel.savedSnapshotCount == 6)
        #expect(harness.viewModel.snapshotCompareSession != nil)
    }

    @Test
    @MainActor
    func deletingSavedSnapshotClearsAssignedCompareSlot() throws {
        let harness = try SavedSnapshotHarness()

        harness.viewModel.handleSnapshotSavePrimaryAction()
        harness.viewModel.setSelectedColor(.init(red: 1, green: 0, blue: 0, alpha: 1))
        harness.viewModel.fillAtPoint(.init(x: 4, y: 4))
        harness.viewModel.handleSnapshotSavePrimaryAction()

        let firstSnapshotID = try #require(harness.viewModel.savedSnapshots.first?.id)

        harness.viewModel.openSnapshotCompare()
        let session = try #require(harness.viewModel.snapshotCompareSession)
        harness.viewModel.assignSavedSnapshot(firstSnapshotID, to: .topLeading)
        harness.viewModel.selectSavedSnapshotForCompare(firstSnapshotID)

        #expect(session.assignedSnapshotID(for: .topLeading) == firstSnapshotID)
        #expect(session.selectedSnapshotID == firstSnapshotID)

        harness.viewModel.deleteSavedSnapshot(firstSnapshotID)

        #expect(harness.viewModel.savedSnapshotCount == 1)
        #expect(session.assignedSnapshotID(for: .topLeading) == nil)
        #expect(session.selectedSnapshotID == nil)
    }

    @Test
    @MainActor
    func applyingSelectedSavedSnapshotAppendsCompositeAsNewLayer() throws {
        let harness = try SavedSnapshotHarness()
        let baseLayerID = harness.viewModel.workspace.document.activeLayerID

        harness.viewModel.setSelectedColor(.black)
        harness.viewModel.fillAtPoint(.init(x: 4, y: 4))
        harness.viewModel.handleSnapshotSavePrimaryAction()

        let savedSnapshotID = try #require(harness.viewModel.savedSnapshots.first?.id)

        harness.viewModel.setSelectedColor(.init(red: 1, green: 0, blue: 0, alpha: 1))
        harness.viewModel.fillAtPoint(.init(x: 4, y: 4))

        harness.viewModel.openSnapshotCompare()
        harness.viewModel.selectSavedSnapshotForCompare(savedSnapshotID)
        harness.viewModel.applySelectedSavedSnapshotToMainCanvas()

        #expect(harness.viewModel.snapshotCompareSession == nil)
        #expect(harness.viewModel.workspace.document.layers.count == 3)

        let appendedLayerID = harness.viewModel.workspace.document.activeLayerID
        #expect(appendedLayerID != baseLayerID)

        let appendedPixel = try harness.samplePixel(in: harness.viewModel, x: 8, y: 8, layerID: appendedLayerID)
        #expect(appendedPixel.alpha > 0.99)
        #expect(appendedPixel.red < 0.05)
        #expect(appendedPixel.green < 0.05)
        #expect(appendedPixel.blue < 0.05)
    }

    @Test
    @MainActor
    func visibleCompositeSnapshotPreservesVisibleLayerOpacity() throws {
        let harness = try SavedSnapshotHarness()

        harness.viewModel.setSelectedColor(.black)
        harness.viewModel.fillAtPoint(.init(x: 4, y: 4))
        harness.viewModel.setActiveLayerOpacity(0.5)

        let snapshot = try harness.viewModel.makeVisibleCompositeSnapshot()
        let sampled = try harness.samplePixel(in: snapshot, x: 8, y: 8)
        let expected = LinearPremultipliedColor.black
            .applyingOpacity(0.5)
            .composited(over: .white)
            .srgbUnpremultipliedOverOpaqueBackground

        #expect(abs(sampled.red - expected.red) < 0.03)
        #expect(abs(sampled.green - expected.green) < 0.03)
        #expect(abs(sampled.blue - expected.blue) < 0.03)
        #expect(sampled.alpha > 0.99)
    }

    @Test
    @MainActor
    func snapshotComparePausesActiveTimelapseAndResumesOnExit() throws {
        let harness = try SavedSnapshotHarness()
        let tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        defer {
            harness.viewModel.timelapseRecorder.stopRecording()
            try? FileManager.default.removeItem(at: tempDirectory)
        }

        harness.viewModel.handleSnapshotSavePrimaryAction()
        harness.viewModel.timelapseRecorder.outputDirectory = tempDirectory
        harness.viewModel.toggleTimelapseRecording()
        #expect(harness.viewModel.timelapseRecorder.isRecording)

        harness.viewModel.openSnapshotCompare()
        #expect(harness.viewModel.timelapseRecorder.isRecording == false)

        harness.viewModel.toggleTimelapseRecording()
        #expect(harness.viewModel.timelapseRecorder.isRecording == false)

        harness.viewModel.cancelSnapshotCompare()
        #expect(harness.viewModel.timelapseRecorder.isRecording)
    }

    @Test
    @MainActor
    func recoveryAutosavePersistsSavedSnapshotsThroughBackgroundArchiveWrite() async throws {
        let harness = try SavedSnapshotHarness(canvasSize: .init(width: 16, height: 12))
        defer {
            try? FileManager.default.removeItem(at: harness.recoveryRootURL)
        }

        harness.viewModel.handleSnapshotSavePrimaryAction()
        let savedSnapshot = try #require(harness.viewModel.savedSnapshots.first)
        harness.viewModel.debugPerformRecoveryAutosaveNowForTests()

        for _ in 0..<300 where !harness.viewModel.hasRecoveryProject {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(harness.viewModel.hasRecoveryProject)
        let result = try harness.bootstrap.persistenceController.openProject(
            from: harness.bootstrap.persistenceController.recoveryProjectURL
        )
        #expect(result.savedSnapshots.count == 1)
        #expect(result.savedSnapshots.first?.descriptor.id == savedSnapshot.id)
        #expect(result.savedSnapshots.first?.pixels == savedSnapshot.snapshot)
    }

    @Test(arguments: [ArtPixelFormat.rgba8, .rgba16Float]) @MainActor
    func expiredRecoveryBetweenFramesPreservesLightStrokeUntilPenUp(format: ArtPixelFormat) async throws {
        let h = try SavedSnapshotHarness(canvasSize: .init(width: 160, height: 96),
            colorStandard: format == .rgba16Float ? .highPrecision : .stageOneDefault)
        defer { try? FileManager.default.removeItem(at: h.recoveryRootURL) }
        let vm = h.viewModel
        let engine = h.bootstrap.strokeEngine
        vm.addLayer()
        let layer = vm.workspace.document.activeLayerID
        vm.selectTool(.brush)
        vm.setBrushSize(22)
        vm.setBrushBuildMode(.opacityCap)
        vm.setBrushSpacingPercent(5)
        vm.setPressureSizeAmount(0.23)
        vm.setPressureOpacityAmount(1)
        vm.setPressureSensitivity(1.16)
        vm.setOpacityCurveValues(low: 0.045, mid: 0.784, high: 1)

        func renderFrame() throws {
            let command = try #require(h.bootstrap.metalContext.commandQueue.makeCommandBuffer())
            _ = vm.flushPendingBrushWork(into: command)
            command.commit()
            command.waitUntilCompleted()
            try #require(command.status == .completed)
        }

        // Retain a previous stroke for adjustment, then render a second one without lifting.
        vm.beginStrokeIfNeeded()
        vm.applyStroke(samples: [.init(location: .init(x: 18, y: 18), pressure: 1)])
        vm.endStroke()
        try renderFrame()
        vm.beginStrokeIfNeeded()
        vm.applyStroke(samples: stride(from: 20, through: 130, by: 2).map {
            .init(location: .init(x: Double($0), y: 68), pressure: 0.1)
        })
        try renderFrame()
        try #require(engine.hasPendingBrushCommitJobs && !engine.hasPendingBrushWork)
        let preview = try #require(engine.displayTexture(for: layer))
        let visible = try h.bootstrap.textureSerializer.samplePixel(texture: preview, x: 60, y: 68)
        try #require(visible.alpha > 0)

        vm.debugExpireRecoveryAutosaveDeadlineForTests()
        vm.debugPerformRecoveryAutosaveNowForTests()
        #expect(vm.debugRecoveryAutosaveIsScheduled)
        #expect(!vm.debugRecoveryAutosaveWriteInFlight)
        #expect(engine.displayTexture(for: layer) != nil)
        vm.applyStroke(samples: [.init(location: .init(x: 132, y: 68), pressure: 0.1)])
        vm.endStroke()
        try renderFrame()
        vm.debugPerformRecoveryAutosaveNowForTests()
        for _ in 0..<300 where !vm.hasRecoveryProject { try await Task.sleep(for: .milliseconds(10)) }
        try #require(vm.hasRecoveryProject)
        let persistence = h.bootstrap.persistenceController
        let recovered = try persistence.openProject(from: persistence.recoveryProjectURL)
        let saved = try #require(recovered.layerSnapshots.first { $0.layerID == layer })
        #expect(try h.samplePixel(in: saved.texture, x: 60, y: 68) == visible)
        #expect(try h.samplePixel(in: vm, x: 60, y: 68) == visible)
        vm.undo()
        #expect(try h.samplePixel(in: vm, x: 60, y: 68).alpha == 0)
        #expect(try h.samplePixel(in: vm, x: 18, y: 18).alpha > 0)
        vm.redo()
        #expect(try h.samplePixel(in: vm, x: 60, y: 68) == visible)
    }

    @Test
    @MainActor
    func expiredRecoveryDeadlineCommitsRetainedBrushJobsAndWritesRecovery() async throws {
        let harness = try SavedSnapshotHarness(canvasSize: .init(width: 64, height: 64))
        defer {
            try? FileManager.default.removeItem(at: harness.recoveryRootURL)
        }

        harness.viewModel.beginStrokeIfNeeded()
        harness.viewModel.applyStroke(samples: [
            .init(location: .init(x: 12, y: 12), pressure: 1),
            .init(location: .init(x: 48, y: 48), pressure: 1),
        ])
        harness.viewModel.endStroke()
        let commandBuffer = try #require(harness.bootstrap.metalContext.commandQueue.makeCommandBuffer())
        _ = harness.viewModel.flushPendingBrushWork(into: commandBuffer)
        commandBuffer.commit()
        #expect(harness.bootstrap.strokeEngine.hasPendingBrushCommitJobs)

        harness.viewModel.debugExpireRecoveryAutosaveDeadlineForTests()
        harness.viewModel.debugPerformRecoveryAutosaveNowForTests()
        for _ in 0..<300 where !harness.viewModel.hasRecoveryProject {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(harness.viewModel.hasRecoveryProject)
        #expect(harness.bootstrap.strokeEngine.hasPendingBrushCommitJobs == false)
    }

    @Test
    @MainActor
    func concurrentRecoveryAutosavesUseIsolatedInjectedLocations() async throws {
        let first = try SavedSnapshotHarness(canvasSize: .init(width: 12, height: 10))
        let second = try SavedSnapshotHarness(canvasSize: .init(width: 14, height: 8))
        defer {
            try? FileManager.default.removeItem(at: first.recoveryRootURL)
            try? FileManager.default.removeItem(at: second.recoveryRootURL)
        }

        #expect(
            first.bootstrap.persistenceController.recoveryProjectURL
                != second.bootstrap.persistenceController.recoveryProjectURL
        )
        first.viewModel.handleSnapshotSavePrimaryAction()
        second.viewModel.handleSnapshotSavePrimaryAction()
        let firstID = try #require(first.viewModel.savedSnapshots.first?.id)
        let secondID = try #require(second.viewModel.savedSnapshots.first?.id)

        first.viewModel.debugPerformRecoveryAutosaveNowForTests()
        second.viewModel.debugPerformRecoveryAutosaveNowForTests()
        for _ in 0..<300 where
            !first.viewModel.hasRecoveryProject || !second.viewModel.hasRecoveryProject {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(first.viewModel.hasRecoveryProject)
        #expect(second.viewModel.hasRecoveryProject)
        let firstResult = try first.bootstrap.persistenceController.openProject(
            from: first.bootstrap.persistenceController.recoveryProjectURL
        )
        let secondResult = try second.bootstrap.persistenceController.openProject(
            from: second.bootstrap.persistenceController.recoveryProjectURL
        )
        #expect(firstResult.savedSnapshots.first?.descriptor.id == firstID)
        #expect(secondResult.savedSnapshots.first?.descriptor.id == secondID)
        #expect(firstResult.workspace.document.canvasSize == .init(width: 12, height: 10))
        #expect(secondResult.workspace.document.canvasSize == .init(width: 14, height: 8))
    }
}

@MainActor
private struct SavedSnapshotHarness {
    let bootstrap: AppBootstrap
    let viewModel: WorkspaceViewModel
    let recoveryRootURL: URL

    init(canvasSize: CanvasSize = .init(width: 64, height: 64), colorStandard: ArtColorStandard = .stageOneDefault) throws {
        guard let metalContext = MetalDeviceContext() else {
            throw SavedSnapshotHarnessError.metalUnavailable
        }
        let workspaceStore = WorkspaceStore(state: .stageOneDefault)
        workspaceStore.updateDocument { document in
            document.canvasSize = canvasSize
            document.colorStandard = colorStandard
        }
        let recoveryRootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "ArtFlex-SavedSnapshotRecovery-\(UUID().uuidString)",
                isDirectory: true
            )
        let bootstrap = try AppBootstrap(
            workspaceStore: workspaceStore,
            metalContext: metalContext,
            layerSurfaceStore: StageOneLayerSurfaceStore(),
            persistenceRecoveryRootURL: recoveryRootURL
        )
        let viewModel = WorkspaceViewModel(bootstrap: bootstrap, installsZoomKeyboardMonitor: false)
        self.bootstrap = bootstrap
        self.viewModel = viewModel
        self.recoveryRootURL = recoveryRootURL
    }

    func samplePixel(
        in viewModel: WorkspaceViewModel,
        x: Int,
        y: Int,
        layerID: LayerID? = nil
    ) throws -> RGBAColor {
        let targetLayerID = layerID ?? viewModel.workspace.document.activeLayerID
        guard
            let surfaceID = bootstrap.layerSurfaceStore.surfaceID(for: targetLayerID),
            let texture = bootstrap.layerSurfaceStore.texture(for: surfaceID)
        else {
            throw SavedSnapshotHarnessError.textureUnavailable
        }
        return try bootstrap.textureSerializer.samplePixel(texture: texture, x: x, y: y)
    }

    func samplePixel(
        in snapshot: LayerTextureSnapshot,
        x: Int,
        y: Int
    ) throws -> RGBAColor {
        guard let texture = bootstrap.layerSurfaceStore.makeTexture(
            width: snapshot.width,
            height: snapshot.height,
            metal: bootstrap.metalContext
        ) else {
            throw SavedSnapshotHarnessError.textureUnavailable
        }
        try bootstrap.textureSerializer.restore(snapshot: snapshot, into: texture)
        return try bootstrap.textureSerializer.samplePixel(texture: texture, x: x, y: y)
    }
}

private enum SavedSnapshotHarnessError: Error {
    case metalUnavailable
    case textureUnavailable
}
