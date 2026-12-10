import Foundation
import Testing
@preconcurrency import Metal
@testable import ArtFlex

struct LayerMergeControllerTests {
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

        if visible { vm.mergeVisibleLayers() } else { vm.mergeActiveLayerDown() }

        #expect(vm.workspace.document.activeLayerID == (visible ? clipped : clipBase))
        #expect(vm.workspace.document.paintLayers.count == 2)
        #expect(try vm.makeVisibleCompositeSnapshot() == before)
        vm.undo()
        #expect(vm.workspace.document.layer(clipped)?.clipTargetLayerID == clipBase)
        #expect(try vm.makeVisibleCompositeSnapshot() == before)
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
