import Foundation
import Testing
@preconcurrency import Metal
@testable import ArtFlex

struct LayerMergeControllerTests {
    @Test(arguments: [ArtPixelFormat.rgba8, .rgba16Float])
    @MainActor
    func mergingDownInTranslucentGroupPreservesOverlapAndUndo(format: ArtPixelFormat) throws {
        let harness = try ConvenienceHarness(colorStandard: format == .rgba16Float ? .highPrecision : .stageOneDefault)
        defer { harness.cleanUp() }
        let vm = harness.vm
        let layers = vm.workspace.document.paintLayers
        try harness.fill(layers[0].id, color: .init(red: 1, green: 0, blue: 0, alpha: 1))
        try harness.fill(layers[1].id, color: .init(red: 0, green: 0, blue: 1, alpha: 1))
        vm.addLayerGroup(containing: Set(layers.map(\.id)))
        let group = try #require(vm.workspace.document.layers.first(where: \.isGroup)?.id)
        harness.bootstrap.workspaceStore.updateDocument { $0.setLayerOpacity(group, opacity: 0.5) }
        let before = try vm.makeVisibleCompositeSnapshot()

        vm.mergeActiveLayerDown()

        #expect(vm.status?.kind == .success)
        #expect(vm.workspace.document.paintLayers.count == 1)
        let result = try #require(vm.workspace.document.layer(layers[0].id))
        #expect(result.parentID == group)
        #expect(result.bakedGroupOpacities == [group: 0.5])
        #expect(try vm.makeVisibleCompositeSnapshot() == before)
        let mergedPixels = try vm.makeVisibleCompositeTexture()
        let overlap = try harness.bootstrap.textureSerializer.samplePixel(texture: mergedPixels, x: 0, y: 0)
        #expect(abs(overlap.alpha - 0.75) < 0.005)
        vm.undo()
        #expect(vm.workspace.document.paintLayers.allSatisfy { $0.parentID == group && $0.bakedGroupOpacities == nil })
        #expect(try vm.makeVisibleCompositeSnapshot() == before)
        vm.redo()
        #expect(vm.workspace.document.layer(result.id)?.bakedGroupOpacities == [group: 0.5])
        #expect(try vm.makeVisibleCompositeSnapshot() == before)
    }

    @Test @MainActor
    func repeatedMergeBakesCurrentGroupOpacityOnceAndSurvivesArchiveAndImport() throws {
        let harness = try ConvenienceHarness()
        defer { harness.cleanUp() }
        let vm = harness.vm
        let store = harness.bootstrap.workspaceStore
        let originals = vm.workspace.document.paintLayers.map(\.id)
        for id in originals { try harness.fill(id, color: .black) }
        vm.addLayerGroup(containing: Set(originals))
        let group = try #require(vm.workspace.document.layers.first(where: \.isGroup)?.id)
        store.updateDocument { $0.setLayerOpacity(group, opacity: 0.5) }
        vm.mergeActiveLayerDown()
        vm.addLayer()
        try harness.fill(harness.layerID, color: .black)
        let before = try vm.makeVisibleCompositeSnapshot()
        vm.mergeActiveLayerDown()
        #expect(vm.workspace.document.paintLayers.count == 1)
        #expect(try vm.makeVisibleCompositeSnapshot() == before)

        let payload = try harness.bootstrap.persistenceController.captureProjectPayload()
        let archive = harness.root.appendingPathComponent("Flattened.artflex", isDirectory: true)
        let manifest = try ProjectArchiveV2Writer().write(payload, to: archive)
        #expect(manifest.minimumReaderVersion == ProjectArchiveV2Manifest.bakedGroupOpacityReaderVersion)
        let reopened = try ProjectArchiveV2Reader().read(from: archive)
        let id = vm.workspace.document.activeLayerID
        #expect(reopened.package.document.layer(id)?.bakedGroupOpacities == [group: 0.5])
        #expect(reopened.package.document.effectiveLayerOpacity(id) == 1)
        #expect(OpenRasterCodec.unsupportedLayers(reopened.package.document).count == 1)

        var edited = reopened.package.document
        edited.setLayerOpacity(group, opacity: 0.25)
        #expect(edited.effectiveLayerOpacity(id) == 0.5)
        edited.setLayerOpacity(group, opacity: 0.75)
        #expect(edited.effectiveLayerOpacity(id) == 1)
        edited.setParent([id], groupID: nil)
        #expect(edited.effectiveLayerOpacity(id) == 1)
        edited.setParent([id], groupID: group)
        #expect(edited.duplicateActiveLayer()?.bakedGroupOpacities == [group: 0.5])
        _ = edited.removeGroupKeepingChildren(group)
        #expect(!edited.hasBakedGroupOpacity)

        var destination = ArtDocument.stageOneDefault()
        destination.canvasSize = reopened.package.document.canvasSize
        let imported = try LayerSubsetImport.prepare(source: reopened, selected: [id],
            destination: destination, name: "导入组")
        let importedLayer = try #require(imported.document.layer(imported.document.activeLayerID))
        let importedGroup = try #require(importedLayer.parentID)
        #expect(importedGroup != group)
        #expect(importedLayer.bakedGroupOpacities == [importedGroup: 0.5])
        #expect(imported.document.effectiveLayerOpacity(importedLayer.id) == 1)

        // A stored branch has its own reader floor. The unaffected main drawing
        // remains readable by older versions that can preserve the opaque asset.
        let branch = try IdeationBranchArchive.encode(payload, name: "保留半透明组合并", limits: .standard)
        var host = payload
        _ = host.package.document.removeGroupKeepingChildren(group)
        host.package.document.storedBranches = [branch]
        let hostURL = harness.root.appendingPathComponent("Host.artflex", isDirectory: true)
        let hostManifest = try ProjectArchiveV2Writer().write(host, to: hostURL)
        #expect(hostManifest.minimumReaderVersion < ProjectArchiveV2Manifest.bakedGroupOpacityReaderVersion)
        let hostPayload = try ProjectArchiveV2Reader().read(from: hostURL)
        let stored = try #require(hostPayload.package.document.storedBranches?.first)
        let branchURL = harness.root.appendingPathComponent("Embedded.artflex")
        try stored.project.decoded(maximumBytes: ProjectArchiveReadLimits.standard.maximumUncompressedAssetBytes)
            .write(to: branchURL)
        try ProjectArchiveFlatContainer().withExtractedPackage(from: branchURL, limits: .standard) { packageURL in
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let manifestURL = packageURL.appendingPathComponent(ProjectArchiveV2Manifest.manifestFilename)
            let branchManifest = try decoder.decode(ProjectArchiveV2Manifest.self, from: Data(contentsOf: manifestURL))
            #expect(branchManifest.minimumReaderVersion == ProjectArchiveV2Manifest.bakedGroupOpacityReaderVersion)
        }
        let openedBranch = try IdeationBranchArchive.decode(stored, limits: .standard)
        #expect(openedBranch.package.document.layer(id)?.bakedGroupOpacities == [group: 0.5])
    }

    @Test @MainActor
    func groupOpacityGestureTargetsGroupAndRecordsOneUndo() throws {
        let harness = try ConvenienceHarness()
        defer { harness.cleanUp() }
        let vm = harness.vm
        let active = harness.layerID
        vm.addLayerGroup(containing: [active])
        let group = try #require(vm.workspace.document.layers.first(where: \.isGroup)?.id)
        let initialHistoryID = harness.bootstrap.historyController.currentStateID

        vm.beginLayerOpacityChange(group)
        vm.setLayerOpacity(0.8, for: group)
        vm.setLayerOpacity(0.5, for: group)
        vm.endLayerOpacityChange(group)

        #expect(vm.workspace.document.layer(group)?.opacity == 0.5)
        #expect(vm.workspace.document.layer(active)?.opacity == 1)
        #expect(vm.workspace.document.effectiveLayerOpacity(active) == 0.5)
        #expect(vm.workspace.document.activeLayerID == active)
        vm.undo()
        #expect(vm.workspace.document.layer(group)?.opacity == 1)
        #expect(harness.bootstrap.historyController.currentStateID == initialHistoryID)
        vm.setLayerOpacity(2, for: group)
        vm.setLayerOpacity(.nan, for: group)
        #expect(vm.canRedo)
        vm.redo()
        #expect(vm.workspace.document.layer(group)?.opacity == 0.5)
    }

    @Test @MainActor
    func zeroOpacityOuterGroupDoesNotDiscardPixelsDuringMergeDown() throws {
        let harness = try ConvenienceHarness()
        defer { harness.cleanUp() }
        let vm = harness.vm
        let store = harness.bootstrap.workspaceStore
        let layers = vm.workspace.document.paintLayers.map(\.id)
        for id in layers { try harness.fill(id, color: .black) }
        vm.addLayerGroup(containing: Set(layers))
        let inner = try #require(vm.workspace.document.layers.first(where: \.isGroup)?.id)
        var outerID: LayerID?
        store.updateDocument { document in
            let parent = document.addGroup()
            _ = document.setParent([inner], groupID: parent.id)
            document.setLayerOpacity(inner, opacity: 0.5)
            outerID = parent.id
        }
        let outer = try #require(outerID)
        let visible = try vm.makeVisibleCompositeSnapshot()
        store.updateDocument { $0.setLayerOpacity(outer, opacity: 0) }
        let hidden = try vm.makeVisibleCompositeSnapshot()

        vm.mergeActiveLayerDown()

        #expect(vm.workspace.document.paintLayers.first?.parentID == inner)
        #expect(vm.workspace.document.paintLayers.first?.bakedGroupOpacities == [inner: 0.5])
        #expect(try vm.makeVisibleCompositeSnapshot() == hidden)
        store.updateDocument { $0.setLayerOpacity(outer, opacity: 1) }
        #expect(try vm.makeVisibleCompositeSnapshot() == visible)
    }

    @Test
    func groupMergeRejectsInterleavedPaintAndExternalClipDependencies() throws {
        var document = ArtDocument.stageOneDefault()
        let original = document.paintLayers.map(\.id)
        let upper = try #require(original.last)
        let extra = document.addLayer()
        let group = document.addGroup(containing: Set(original))
        document.setLayerOpacity(group.id, opacity: 0.5)
        document.setActiveLayer(upper)
        let movedBetween = document.moveLayer(extra.id, toIndex: 1)
        #expect(movedBetween)
        let interleaved = try #require(document.activeMergeDownContext)
        #expect(throws: CanvasResourceError.self) {
            try LayerMergeDownPlan(document: document, context: interleaved)
        }

        let movedAbove = document.moveLayer(extra.id, toIndex: 2)
        let reparented = document.setParent([extra.id], groupID: group.id)
        let didClip = document.toggleLayerClipping(extra.id)
        #expect(movedAbove && reparented && didClip)
        let clipped = try #require(document.activeMergeDownContext)
        #expect(throws: CanvasResourceError.self) {
            try LayerMergeDownPlan(document: document, context: clipped)
        }
    }


    @Test @MainActor
    func unsafeBackdropMergePreservesLayersAndRedo() throws {
        let harness = try ConvenienceHarness()
        defer { harness.cleanUp() }
        let vm = harness.vm
        let bottom = try #require(vm.workspace.document.paintLayers.first?.id)
        try harness.fill(bottom, color: .white)
        let lower = harness.layerID
        try harness.fill(lower, color: .black)
        vm.addLayer()
        let upper = harness.layerID
        try harness.fill(upper, color: .white)
        vm.setLayerBlendMode(upper, blendMode: .multiply)
        vm.addLayerGroup(containing: [lower, upper])
        let group = try #require(vm.workspace.document.layers.first(where: \.isGroup)?.id)
        harness.bootstrap.workspaceStore.updateDocument { $0.setLayerOpacity(group, opacity: 0.5) }
        vm.addLayer()
        vm.undo()
        try #require(vm.canRedo)
        let before = try vm.makeVisibleCompositeSnapshot()
        let historyID = harness.bootstrap.historyController.currentStateID

        vm.mergeActiveLayerDown()

        #expect(vm.status?.message.contains("依赖下方内容") == true)
        #expect(vm.workspace.document.paintLayers.count == 3)
        #expect(try vm.makeVisibleCompositeSnapshot() == before)
        #expect(harness.bootstrap.historyController.currentStateID == historyID)
        #expect(vm.canRedo)
    }

    @Test(arguments: [false, true])
    @MainActor
    func failedMergeKeepsLayerPixelsAndRedo(visible: Bool) throws {
        let harness = try ConvenienceHarness()
        defer { harness.cleanUp() }
        let vm = harness.vm
        let active = harness.layerID
        try harness.fill(active, color: .black)
        vm.setLayerBlendMode(active, blendMode: .multiply)
        vm.addLayer()
        vm.undo()
        try #require(vm.canRedo)
        let before = vm.workspace.document
        let pixels = try harness.snapshot(active)
        let historyID = harness.bootstrap.historyController.currentStateID
        let presenter = harness.bootstrap.canvasPresenter
        presenter.debugPreventsCompositeTextureAllocation = true
        defer { presenter.debugPreventsCompositeTextureAllocation = false }

        if visible { vm.mergeVisibleLayers() } else { vm.mergeActiveLayerDown() }

        #expect(vm.status?.kind == .error)
        #expect(vm.workspace.document == before)
        #expect(try harness.snapshot(active) == pixels)
        #expect(harness.bootstrap.historyController.currentStateID == historyID)
        #expect(vm.canRedo)
    }

    @Test(arguments: [false, true])
    @MainActor
    func mergingWithHiddenClipBaseDoesNotRevealClippedPixels(visible: Bool) throws {
        let harness = try ConvenienceHarness()
        defer { harness.cleanUp() }
        let vm = harness.vm
        let bottom = try #require(vm.workspace.document.paintLayers.first?.id)
        let clipBase = harness.layerID
        try harness.fill(bottom, color: .white)
        try harness.fill(clipBase, color: .white)
        vm.addLayer()
        let clipped = harness.layerID
        try harness.fill(clipped, color: .black)
        vm.toggleLayerClipping(clipped)
        try #require(vm.workspace.document.layer(clipped)?.clipTargetLayerID == clipBase)
        vm.setLayerVisibility(clipBase, isVisible: false)
        let before = try vm.makeVisibleCompositeSnapshot()
        let original = try harness.snapshot(clipped)
        if visible {
            let history = harness.bootstrap.historyController.currentStateID
            vm.mergeVisibleLayers()
            // Only the background contributes. A no-op must not consume a history step.
            #expect(harness.bootstrap.historyController.currentStateID == history)
            #expect(vm.workspace.document.paintLayers.count == 3)
            #expect(try harness.snapshot(clipped) == original)
            vm.addLayer()
            let other = harness.layerID
            vm.mergeVisibleLayers()
            #expect(vm.workspace.document.activeLayerID == other)
            #expect(vm.workspace.document.paintLayers.count == 3)
            #expect(vm.workspace.document.layer(clipped)?.clipTargetLayerID == clipBase)
            #expect(try harness.snapshot(clipped) == original)
        } else {
            vm.mergeActiveLayerDown()
            #expect(vm.workspace.document.activeLayerID == clipBase)
            #expect(vm.workspace.document.paintLayers.count == 2)
        }
        #expect(try vm.makeVisibleCompositeSnapshot() == before)
        vm.undo()
        #expect(vm.workspace.document.layer(clipped)?.clipTargetLayerID == clipBase)
        #expect(try vm.makeVisibleCompositeSnapshot() == before)
        #expect(try harness.snapshot(clipped) == original)
    }

    @Test @MainActor
    func mergingVisibleLayersBakesGroupOpacityOnlyOnce() throws {
        let harness = try ConvenienceHarness()
        defer { harness.cleanUp() }
        let vm = harness.vm
        let layerIDs = vm.workspace.document.paintLayers.map(\.id)
        for id in layerIDs { try harness.fill(id, color: .black) }
        vm.addLayerGroup(containing: Set(layerIDs))
        let group = try #require(vm.workspace.document.layers.first(where: \.isGroup)?.id)
        harness.bootstrap.workspaceStore.updateDocument { document in
            document.setLayerOpacity(group, opacity: 0.5)
        }
        let before = try vm.makeVisibleCompositeSnapshot()

        vm.mergeVisibleLayers()

        #expect(vm.workspace.document.paintLayers.count == 1)
        #expect(vm.workspace.document.paintLayers.first?.parentID == nil)
        #expect(try vm.makeVisibleCompositeSnapshot() == before)
        vm.undo()
        #expect(vm.workspace.document.paintLayers.allSatisfy { $0.parentID == group })
        #expect(try vm.makeVisibleCompositeSnapshot() == before)
    }

    @Test @MainActor
    func mergingDownInsideHiddenGroupPreservesItsDrawing() throws {
        let harness = try ConvenienceHarness()
        defer { harness.cleanUp() }
        let vm = harness.vm
        let layerIDs = vm.workspace.document.paintLayers.map(\.id)
        try harness.fill(try #require(layerIDs.last), color: .black)
        vm.addLayerGroup(containing: Set(layerIDs))
        let group = try #require(vm.workspace.document.layers.first(where: \.isGroup)?.id)
        let before = try vm.makeVisibleCompositeSnapshot()

        vm.setLayerVisibility(group, isVisible: false)
        vm.mergeActiveLayerDown()
        #expect(vm.workspace.document.paintLayers.count == 1)
        #expect(vm.workspace.document.paintLayers.first?.parentID == group)
        vm.setLayerVisibility(group, isVisible: true)
        #expect(try vm.makeVisibleCompositeSnapshot() == before)
    }

    @Test @MainActor
    func lockedGroupBlocksBothMergeCommandsBeforeEditing() throws {
        let harness = try ConvenienceHarness()
        defer { harness.cleanUp() }
        let vm = harness.vm
        vm.addLayerGroup(containing: Set(vm.workspace.document.paintLayers.map(\.id)))
        let group = try #require(vm.workspace.document.layers.first { $0.isGroup })
        vm.toggleLayerLock(group.id)
        let lockedDocument = vm.workspace.document
        let historyID = harness.bootstrap.historyController.currentStateID
        #expect(lockedDocument.activeMergeDownContext != nil)
        #expect(lockedDocument.mergeVisibleContext != nil)

        vm.mergeActiveLayerDown()
        #expect(vm.status?.message == "锁定图层无法合并")
        #expect(vm.workspace.document == lockedDocument)
        vm.mergeVisibleLayers()
        #expect(vm.status?.message == "锁定图层无法合并")
        #expect(vm.workspace.document == lockedDocument)
        #expect(harness.bootstrap.historyController.currentStateID == historyID)
    }

    @Test
    func compositeAllocationFailureDoesNotFallBackOrOverwriteDestination() throws {
        let metal = try #require(MetalDeviceContext())
        let presenter = try StageOneCanvasPresenter(device: metal.device)
        let controller = LayerMergeController(metalContext: metal, canvasPresenter: presenter)
        let store = StageOneLayerSurfaceStore()
        let source = try #require(store.makeTexture(width: 4, height: 4, metal: metal))
        let target = try #require(store.makeTexture(width: 4, height: 4, metal: metal))
        let serializer = LayerTextureSerializer(metalContext: metal)
        let before = opaqueColorSnapshot(width: 4, height: 4, red: 0, green: 0, blue: 255)
        try serializer.restore(snapshot: before, into: target)
        try serializer.restore(snapshot: opaqueColorSnapshot(width: 4, height: 4,
            red: 255, green: 0, blue: 0), into: source)
        presenter.debugPreventsCompositeTextureAllocation = true
        #expect(throws: (any Error).self) {
            try controller.mergeVisible(layers: [
                .init(texture: target, opacity: 1),
                .init(texture: source, opacity: 1, blendMode: .multiply)
            ], into: target)
        }
        #expect(try serializer.snapshot(texture: target) == before)
        presenter.debugPreventsCompositeTextureAllocation = false
        try controller.mergeVisible(layers: [
            .init(texture: target, opacity: 1),
            .init(texture: source, opacity: 1, blendMode: .multiply)
        ], into: target)
        #expect(try serializer.snapshot(texture: target) != before)
    }

    @Test
    func mergeVisibleCompositesVisibleLayersInOrder() throws {
        guard let metalContext = MetalDeviceContext() else {
            Issue.record("Metal unavailable")
            return
        }

        let serializer = LayerTextureSerializer(metalContext: metalContext)
        let canvasPresenter = try StageOneCanvasPresenter(device: metalContext.device)
        let mergeController = LayerMergeController(
            metalContext: metalContext,
            canvasPresenter: canvasPresenter
        )
        let layerSurfaceStore = StageOneLayerSurfaceStore()

        guard
            let destinationTexture = layerSurfaceStore.makeTexture(width: 4, height: 4, metal: metalContext),
            let sourceTexture = layerSurfaceStore.makeTexture(width: 4, height: 4, metal: metalContext)
        else {
            Issue.record("Texture allocation failed")
            return
        }

        try serializer.restore(
            snapshot: opaqueColorSnapshot(width: 4, height: 4, red: 0, green: 0, blue: 255),
            into: destinationTexture
        )
        try serializer.restore(
            snapshot: opaqueColorSnapshot(width: 4, height: 4, red: 255, green: 0, blue: 0),
            into: sourceTexture
        )

        try mergeController.mergeVisible(
            layers: [
                (texture: destinationTexture, opacity: 1, isVisible: true),
                (texture: sourceTexture, opacity: 0.5, isVisible: true)
            ],
            into: destinationTexture
        )

        let sampled = try serializer.samplePixel(texture: destinationTexture, x: 0, y: 0)
        #expect(sampled.red > 0.45)
        #expect(sampled.blue > 0.45)
        #expect(sampled.green < 0.05)
        #expect(sampled.alpha > 0.99)
    }

    @Test
    func enhancedCompositorAppliesMultiplyAndClipping() throws {
        guard let metalContext = MetalDeviceContext() else {
            Issue.record("Metal unavailable")
            return
        }
        let serializer = LayerTextureSerializer(metalContext: metalContext)
        let presenter = try StageOneCanvasPresenter(device: metalContext.device)
        let controller = LayerMergeController(metalContext: metalContext, canvasPresenter: presenter)
        let store = StageOneLayerSurfaceStore()
        guard let base = store.makeTexture(width: 2, height: 1, metal: metalContext),
              let source = store.makeTexture(width: 2, height: 1, metal: metalContext),
              let targetMask = store.makeTexture(
                width: 2,
                height: 1,
                pixelFormat: .r8Unorm,
                metal: metalContext
              ) else {
            Issue.record("Texture allocation failed")
            return
        }

        let baseSnapshot = LayerTextureSnapshot(
            width: 2,
            height: 1,
            bytesPerRow: 8,
            pixelData: Data([255, 0, 0, 255, 0, 0, 0, 0])
        )
        try serializer.restore(snapshot: baseSnapshot, into: base)
        try serializer.restore(
            snapshot: opaqueColorSnapshot(width: 2, height: 1, red: 255, green: 0, blue: 0),
            into: source
        )
        try controller.mergeVisible(
            layers: [
                CanvasLayerCompositeInput(texture: base, opacity: 1),
                CanvasLayerCompositeInput(
                    texture: source,
                    opacity: 1,
                    blendMode: .multiply,
                    clipMaskTexture: base
                )
            ],
            into: base
        )

        let clippedOpaque = try serializer.samplePixel(texture: base, x: 0, y: 0)
        let clippedTransparent = try serializer.samplePixel(texture: base, x: 1, y: 0)
        #expect(clippedOpaque.red < 0.05)
        #expect(clippedOpaque.blue < 0.05)
        #expect(clippedOpaque.alpha > 0.99)
        #expect(clippedTransparent.alpha < 0.01)

        try serializer.restore(
            snapshot: opaqueColorSnapshot(width: 2, height: 1, red: 0, green: 0, blue: 255),
            into: base
        )
        try serializer.restore(
            snapshot: LayerTextureSnapshot(
                width: 2,
                height: 1,
                bytesPerRow: 2,
                pixelData: Data([0, 255])
            ),
            into: targetMask
        )
        try controller.mergeVisible(
            layers: [
                CanvasLayerCompositeInput(
                    texture: base,
                    opacity: 1,
                    layerMaskTexture: targetMask
                ),
                CanvasLayerCompositeInput(
                    texture: source,
                    opacity: 1,
                    clipMaskTexture: base,
                    clipLayerMaskTexture: targetMask
                )
            ],
            into: base
        )

        let maskedOut = try serializer.samplePixel(texture: base, x: 0, y: 0)
        let maskedIn = try serializer.samplePixel(texture: base, x: 1, y: 0)
        #expect(maskedOut.alpha < 0.01)
        #expect(maskedIn.red > 0.99)
        #expect(maskedIn.blue < 0.01)
        #expect(maskedIn.alpha > 0.99)
    }

    @Test
    func curveAdjustmentInputChangesAccumulatedBackdropWithoutPaintingPixels() throws {
        guard let metalContext = MetalDeviceContext() else {
            Issue.record("Metal unavailable")
            return
        }
        let serializer = LayerTextureSerializer(metalContext: metalContext)
        let presenter = try StageOneCanvasPresenter(device: metalContext.device)
        let controller = LayerMergeController(metalContext: metalContext, canvasPresenter: presenter)
        let store = StageOneLayerSurfaceStore()
        guard let base = store.makeTexture(width: 2, height: 2, metal: metalContext),
              let adjustmentPlaceholder = store.makeTexture(width: 2, height: 2, metal: metalContext) else {
            Issue.record("Texture allocation failed")
            return
        }

        try serializer.restore(
            snapshot: opaqueColorSnapshot(width: 2, height: 2, red: 64, green: 64, blue: 64),
            into: base
        )
        try serializer.restore(
            snapshot: opaqueColorSnapshot(width: 2, height: 2, red: 0, green: 0, blue: 0),
            into: adjustmentPlaceholder
        )

        var parameters = CurveAdjustmentParameters.neutral
        parameters.rgbCurve = CurveChannelState(points: [
            .init(x: 0, y: 0),
            .init(x: 0.5, y: 0.85),
            .init(x: 1, y: 1)
        ])
        try controller.mergeVisible(
            layers: [
                CanvasLayerCompositeInput(texture: base, opacity: 1),
                CanvasLayerCompositeInput(
                    texture: adjustmentPlaceholder,
                    opacity: 1,
                    curveAdjustmentLUTs: CurveLUTBuilder.buildAll(from: parameters)
                )
            ],
            into: base
        )

        let adjusted = try serializer.samplePixel(texture: base, x: 0, y: 0)
        #expect(adjusted.red > 0.45)
        #expect(adjusted.green > 0.45)
        #expect(adjusted.blue > 0.45)
        #expect(adjusted.alpha > 0.99)
    }

    @Test
    func compositorReleasesIdleTexturesFromPreviousDrawableSize() throws {
        guard let metalContext = MetalDeviceContext() else {
            Issue.record("Metal unavailable")
            return
        }
        let presenter = try StageOneCanvasPresenter(device: metalContext.device)
        let controller = LayerMergeController(metalContext: metalContext, canvasPresenter: presenter)
        let store = StageOneLayerSurfaceStore()

        for size in [64, 128] {
            guard let destination = store.makeTexture(width: size, height: size, metal: metalContext),
                  let source = store.makeTexture(width: size, height: size, metal: metalContext),
                  let mask = store.makeTexture(
                    width: size,
                    height: size,
                    pixelFormat: .r8Unorm,
                    metal: metalContext
                  ) else {
                Issue.record("Texture allocation failed")
                return
            }
            try controller.mergeVisible(
                layers: [
                    CanvasLayerCompositeInput(texture: destination, opacity: 1),
                    CanvasLayerCompositeInput(texture: source, opacity: 1, layerMaskTexture: mask)
                ],
                into: destination
            )

            let dimensions = presenter.debugCompositeTexturePoolDimensions()
            #expect(!dimensions.isEmpty)
            #expect(dimensions.allSatisfy { $0.width == size && $0.height == size })
        }
    }
}

private func opaqueColorSnapshot(
    width: Int,
    height: Int,
    red: UInt8,
    green: UInt8,
    blue: UInt8
) -> LayerTextureSnapshot {
    let bytesPerRow = width * 4
    var pixels = [UInt8](repeating: 0, count: bytesPerRow * height)
    for offset in stride(from: 0, to: pixels.count, by: 4) {
        pixels[offset] = blue
        pixels[offset + 1] = green
        pixels[offset + 2] = red
        pixels[offset + 3] = 255
    }
    return LayerTextureSnapshot(
        width: width,
        height: height,
        bytesPerRow: bytesPerRow,
        pixelData: Data(pixels)
    )
}
