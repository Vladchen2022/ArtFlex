import AppKit
import Testing
@testable import ArtFlex

@Suite(.serialized)
@MainActor
struct SimplePaintingTests {
    @Test func configurationsRoundTripIndependentOrderedBrushesAndRejectInvalidEntries() throws {
        let library = testBrushLibrary
        let sketch = SimplePaintingProfile(name: "速写", enabledTools: [.eraser], brushIDs: ["p2", "p1"], layerLimit: 1)
        let paint = SimplePaintingProfile(name: "速涂", enabledTools: [.smudge, .lassoFill], brushIDs: ["p3"], layerLimit: 5)
        let saved = try JSONEncoder().encode([sketch, paint])
        #expect(try JSONDecoder().decode([SimplePaintingProfile].self, from: saved) == [sketch, paint])
        #expect(sketch.resolvedBrushes(in: library).map(\.id) == ["p2", "p1"])
        #expect(!sketch.allows(.smudge))
        #expect(sketch.allows(.brush))
        var invalid = paint
        invalid.brushIDs = (0..<11).map { "p\($0)" }
        #expect(invalid.configurationIssue(in: library) != nil)
        invalid.brushIDs = ["已删除"]
        #expect(invalid.configurationIssue(in: library)?.contains("缺失") == true)
        let fresh = SimplePaintingProfile.brushChoices(in: .stageOneDefault)
        #expect(fresh.count == 1)
        invalid.brushIDs = fresh.map(\.id)
        #expect(invalid.configurationIssue(in: .stageOneDefault) == nil)
    }

    @Test func entryCountsHiddenLockedAndGroupedLayersAndRejectsMaskAndBlend() {
        let profile = SimplePaintingProfile(name: "三层", brushIDs: ["p1"])
        var document = ArtDocument.stageOneDefault()
        _ = document.addLayer()
        let child = document.activeLayerID
        _ = document.addGroup(containing: [child])
        document.setLayerVisibility(child, isVisible: false)
        document.toggleLayerLock(child)
        #expect(profile.documentIssue(document) == nil)
        _ = document.addLayer()
        #expect(profile.documentIssue(document)?.contains("4 层") == true)
        document.removeActiveLayer()
        let index = document.layers.firstIndex { $0.id == child }!
        document.layers[index].blendMode = .multiply
        #expect(profile.documentIssue(document)?.contains("非正常混合") == true)
        document.layers[index].blendMode = .normal
        document.layers[index].mask = .init(isEnabled: false)
        #expect(profile.documentIssue(document)?.contains("蒙版") == true)
    }

    @Test func modesRestoreNormalToolsAndUseSeparateBrushesWithoutTouchingEraserOrSmudge() throws {
        let h = try makeHarness(); defer { h.cleanUp() }
        let vm = h.vm
        vm.selectTool(.eraser)
        vm.setBrushSize(63)
        vm.selectTool(.bucket)
        vm.setBrushSize(47)
        let normal = vm.workspace.toolSession
        let document = vm.workspace.document
        let sketch = SimplePaintingProfile(name: "速写", enabledTools: [.eraser, .smudge], brushIDs: ["p1", "p2"])
        let paint = SimplePaintingProfile(name: "速涂", brushIDs: ["p3"], layerLimit: 5)
        #expect(vm.enterSimplePainting(sketch))
        #expect(vm.simpleBrushPresetID == "p1")
        vm.applyBrushPreset("p3")
        #expect(vm.simpleBrushPresetID == "p1")

        vm.selectTool(.eraser)
        #expect(vm.workspace.toolSession.brush.size == 63)
        #expect(vm.handleKeyDown(keyEvent("2", 19, at: 1)))
        #expect(vm.workspace.toolSession.activeTool == .brush)
        #expect(vm.simpleBrushPresetID == "p2")
        #expect(vm.workspace.toolSession.eraserBrush == normal.eraserBrush)
        #expect(vm.workspace.toolSession.effectiveSmudgeBrush == normal.effectiveSmudgeBrush)
        vm.selectTool(.textureFill)
        #expect(vm.workspace.toolSession.activeTool == .brush)
        #expect(vm.command("transform") == nil)
        #expect(vm.command("mask") == nil)
        vm.addMaskToActiveLayer()
        vm.setLayerBlendMode(h.layerID, blendMode: .multiply)
        #expect(vm.workspace.document == document)

        vm.setBrushSize(25)
        #expect(vm.enterSimplePainting(paint))
        #expect(vm.simpleBrushPresetID == "p3")
        #expect(vm.enterSimplePainting(sketch))
        #expect(vm.simpleBrushPresetID == "p2")
        #expect(vm.workspace.toolSession.brush.size == 25)
        #expect(vm.exitSimplePainting())
        #expect(vm.workspace.toolSession == normal)
        #expect(vm.workspace.document == document)
    }

    @Test func layerLimitCoversNewDuplicateAndImageImportAndHistoryCanExitExplicitly() throws {
        let h = try makeHarness(); defer { h.cleanUp() }
        let vm = h.vm
        vm.addLayer()
        vm.addLayer()
        vm.removeActiveLayer()
        let sketch = SimplePaintingProfile(name: "三层", brushIDs: ["p1"])
        #expect(vm.workspace.document.paintLayers.count == 3)
        #expect(vm.enterSimplePainting(sketch))
        #expect(vm.command("newLayer")?.unavailableReason != nil)
        let document = vm.workspace.document
        let history = h.bootstrap.historyController.currentStateID
        vm.addLayer()
        vm.duplicateActiveLayer()
        let image = NSImage(size: .init(width: 8, height: 8), flipped: false) { rect in
            NSColor.red.setFill()
            rect.fill()
            return true
        }
        #expect(!vm.importDroppedCanvasImage(from: image, centeredAt: .init(x: 24, y: 24)))
        #expect(vm.workspace.document == document)
        #expect(h.bootstrap.historyController.currentStateID == history)
        vm.undo()
        #expect(vm.simpleHistoryExitRequest == .undo)
        #expect(vm.workspace.document == document)
        vm.exitSimplePaintingAndApplyHistory(.undo)
        #expect(!vm.isSimplePainting)
        #expect(vm.workspace.document.paintLayers.count == 4)
    }

    @Test func simplePaintControlsReachTheStrokeAndRestoreTheProfilesSettings() throws {
        let h = try makeHarness(); defer { h.cleanUp() }
        let vm = h.vm
        vm.setPaintJitterAmount(0.2)
        vm.setOilPaintOutputMode(.currentColor)
        let regularBrush = vm.workspace.toolSession.brush
        let profile = SimplePaintingProfile(name: "油画速涂", brushIDs: ["p1"])
        #expect(vm.enterSimplePainting(profile))
        #expect(vm.workspace.toolSession.oilPaintOutputMode == .reservoir)
        vm.setOilPaintEnabled(true)
        #expect(!vm.workspace.toolSession.brush.oilPaint.isEnabled)

        vm.setPaintJitterAmount(0.65)
        vm.setOilPaintEnabled(true)
        vm.setOilPaintNewColorLoad(0.4)
        vm.setOilPaintLightnessFollow(0.6)
        vm.setSelectedColor(.init(red: 0.9, green: 0.2, blue: 0.1, alpha: 1))
        vm.loadSelectedColorIntoOilPaintBrush()
        let samples = [CanvasStrokeSample(location: .init(x: 12, y: 12))]
        let stroke = try #require(h.bootstrap.interactionController.makeStrokeDescriptor(samples: samples)?.stroke)
        #expect(stroke.brush.effectivePaintJitterAmount == 0.65)
        #expect(stroke.pigmentPalette.components.count == 2)

        vm.setOilPaintOutputMode(.currentColor)
        let directStroke = try #require(h.bootstrap.interactionController.makeStrokeDescriptor(samples: samples)?.stroke)
        #expect(directStroke.pigmentPalette.components.isEmpty)
        #expect(vm.exitSimplePainting())
        #expect(vm.workspace.toolSession.brush == regularBrush)
        #expect(vm.workspace.toolSession.oilPaintOutputMode == .currentColor)

        #expect(vm.enterSimplePainting(profile))
        #expect(vm.displayedPaintJitterAmount == 0.65)
        #expect(vm.workspace.toolSession.brush.oilPaint == stroke.brush.oilPaint)
        #expect(vm.workspace.toolSession.oilPaintOutputMode == .currentColor)
        vm.setPaintJitterAmount(0)
        #expect(!vm.workspace.toolSession.brush.oilPaint.isEnabled)
    }

    @Test func newSingleLayerSessionLeavesOriginalDocumentAndModeIntact() throws {
        let h = try makeHarness(); defer { h.cleanUp() }
        let documents = DocumentSessionController(bootstrap: h.bootstrap, model: h.vm, recoveryCatalogRoot: h.root)
        let original = h.vm.workspace.document
        let profile = SimplePaintingProfile(name: "单层速写", brushIDs: ["p1"], layerLimit: 1)
        #expect(!h.vm.enterSimplePainting(profile))
        documents.create(name: "单层草图", size: .init(width: 40, height: 48), dpi: 72, format: .rgba8, simpleProfile: profile)
        #expect(documents.active.workspace.document.paintLayers.count == 1)
        #expect(documents.active.simplePaintingProfile == profile)
        #expect(h.vm.workspace.document == original)
        #expect(!h.vm.isSimplePainting)
    }

    @Test func switchWaitsForPointerAndCropToFinish() throws {
        let h = try makeHarness(); defer { h.cleanUp() }
        let vm = h.vm
        let profile = SimplePaintingProfile(name: "速写", brushIDs: ["p1"])
        vm.momentaryTools.pointerChanged(isDown: true)
        #expect(!vm.enterSimplePainting(profile))
        vm.momentaryTools.pointerChanged(isDown: false)
        #expect(vm.enterSimplePainting(profile))
        vm.selectTool(.canvasCrop)
        vm.beginCanvasCrop(at: .init(x: 10, y: 10), handleRadius: 3)
        vm.endCanvasCrop(at: .init(x: 40, y: 40))
        #expect(vm.canvasCropState.bounds != nil)
        #expect(!vm.exitSimplePainting())
        vm.cancelCanvasCrop()
        #expect(vm.exitSimplePainting())
    }

    @Test func lassoFillUsesFlatColorAndOptionErasesOnlyTheEnclosedPixels() throws {
        let h = try makeHarness(); defer { h.cleanUp() }
        let vm = h.vm
        let profile = SimplePaintingProfile(name: "纯色", brushIDs: ["p1"])
        #expect(vm.enterSimplePainting(profile))
        vm.setBrushJitterAmount(1)
        vm.setPaintJitterAmount(1)
        vm.setSelectedColor(.init(red: 1, green: 0, blue: 0, alpha: 1))
        vm.selectTool(.lassoFill)
        vm.setLassoFillMode(.texture)
        #expect(vm.workspace.toolSession.activeTool == .lassoFill)
        func drawLasso(from low: Double, to high: Double, modifiers: NSEvent.ModifierFlags) {
            let first = CanvasPoint(x: low, y: low)
            let points: [CanvasPoint] = [.init(x: high, y: low), .init(x: high, y: high), .init(x: low, y: high)]
            _ = vm.handleSelectionMouseDown(at: first, modifiers: modifiers)
            for point in points { vm.updateSelection(to: point, modifiers: modifiers) }
            vm.commitSelection(at: first, modifiers: modifiers)
        }
        drawLasso(from: 6, to: 56, modifiers: [])
        #expect(vm.status?.message == "已填充套索区域")
        let filled = try h.snapshot(h.layerID)
        func pixel(_ image: LayerTextureSnapshot, _ x: Int, _ y: Int) -> [UInt8] {
            let offset = y * image.bytesPerRow + x * 4
            return Array(image.pixelData[offset..<(offset + 4)])
        }
        #expect(pixel(filled, 28, 28) == [0, 0, 255, 255])
        #expect(pixel(filled, 46, 46) == pixel(filled, 28, 28))
        #expect(pixel(filled, 0, 0) == [0, 0, 0, 0])

        drawLasso(from: 20, to: 36, modifiers: [.option])
        #expect(vm.status?.message == "已删除套索区域像素")
        let erased = try h.snapshot(h.layerID)
        #expect(pixel(erased, 28, 28) == [0, 0, 0, 0])
        #expect(pixel(erased, 46, 46) == pixel(filled, 46, 46))
        vm.undo()
        #expect(try h.snapshot(h.layerID) == filled)
        vm.redo()
        #expect(try h.snapshot(h.layerID) == erased)
    }

    private var testBrushLibrary: BrushLibraryState {
        let brushes = (1...3).map { index in
            var brush = BrushSettings.stageOneDefault
            brush.size = Float(index * 10)
            return BrushPreset(id: "p\(index)", name: "画笔 \(index)", brush: brush, isBuiltIn: false)
        }
        return BrushLibraryState(presets: brushes, selectedPresetID: brushes.first?.id)
    }

    private func makeHarness() throws -> ConvenienceHarness {
        let h = try ConvenienceHarness()
        h.bootstrap.workspaceStore.updateBrushLibrary { $0 = testBrushLibrary }
        h.vm.setBrushSize(38)
        return h
    }
}
