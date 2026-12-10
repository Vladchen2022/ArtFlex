import Foundation
import ImageIO
import Testing
@testable import ArtFlex

struct CompositePublicationTests {
    @Test @MainActor
    func missingEnabledMaskStopsExportAndKeepsExistingFile() throws {
        let harness = try ConvenienceHarness()
        defer { harness.cleanUp() }
        let file = harness.root.appendingPathComponent("existing.png")
        try FileManager.default.createDirectory(at: harness.root, withIntermediateDirectories: true)
        let original = Data("previous export".utf8)
        try original.write(to: file)
        harness.vm.addMaskToActiveLayer(revealsAll: false)
        try #require(harness.vm.workspace.document.layer(harness.layerID)?.mask?.isEnabled == true)
        harness.bootstrap.layerSurfaceStore.removeMaskTexture(for: harness.layerID)

        #expect(throws: CanvasResourceError.self) { try harness.vm.exportPNG(to: file) }

        #expect(try Data(contentsOf: file) == original)
        #expect(harness.bootstrap.layerSurfaceStore.readMaskTexture(for: harness.layerID) == nil)
    }

    @Test @MainActor
    func aHiddenClipBaseSuppressesItsChainButZeroOpacityStillProvidesGeometry() throws {
        let harness = try ConvenienceHarness()
        defer { harness.cleanUp() }
        var document = harness.vm.workspace.document
        document.layers[1].clipTargetLayerID = document.layers[0].id
        let leaf = document.addLayer()
        document.layers[2].clipTargetLayerID = document.layers[1].id
        document.layers[0].opacity = 0
        let texture = try #require(harness.bootstrap.layerSurfaceStore.surfaceID(for: harness.layerID)
            .flatMap(harness.bootstrap.layerSurfaceStore.readTexture(for:)))
        let visible = try CanvasCompositeInputPlan.make(
            document: document, orderedLayers: [leaf], textureForLayer: { _ in texture },
            enabledMaskTextureForLayer: { _ in nil }
        )
        #expect(visible.entries.map(\.layerID) == [leaf.id])
        #expect(visible.entries.first?.resources == [
            .init(layerID: leaf.id, kind: .content),
            .init(layerID: document.layers[1].id, kind: .content)
        ])

        document.layers[0].isVisible = false
        let hidden = try CanvasCompositeInputPlan.make(
            document: document, orderedLayers: [leaf], textureForLayer: { _ in nil },
            enabledMaskTextureForLayer: { _ in nil }
        )
        #expect(hidden.entries.isEmpty)
    }

    @Test @MainActor
    func allHiddenLayersProduceTransparentCanvasInBothPrecisions() throws {
        for format in [ArtPixelFormat.rgba8, .rgba16Float] {
            var state = WorkspaceState.stageOneDefault
            state.document.canvasSize = .init(width: 8, height: 8)
            state.document.colorStandard = format == .rgba8 ? .stageOneDefault : .highPrecision
            for index in state.document.layers.indices { state.document.layers[index].isVisible = false }
            let bootstrap = try AppBootstrap(workspaceStore: WorkspaceStore(state: state))
            let vm = WorkspaceViewModel(bootstrap: bootstrap, installsZoomKeyboardMonitor: false)
            let result = try vm.makeVisibleCompositeSnapshot()
            #expect(result.encoding == format.encoding)
            #expect(result.pixelData.allSatisfy { $0 == 0 })
        }
    }

    @Test @MainActor
    func pngPublishesOnlyCompleteFilesAndRejectsMalformedSnapshots() throws {
        let harness = try ConvenienceHarness()
        defer { harness.cleanUp() }
        try FileManager.default.createDirectory(at: harness.root, withIntermediateDirectories: true)
        let file = harness.root.appendingPathComponent("previous.png")
        let snapshot = try harness.snapshot(harness.layerID)
        let exporter = harness.bootstrap.pngExporter
        try exporter.export(snapshot: snapshot, to: file)
        let previous = try Data(contentsOf: file)
        try #require(CGImageSourceCreateWithData(previous as CFData, nil) != nil)

        var malformed = snapshot
        malformed.pixelData.removeLast()
        #expect(throws: (any Error).self) { try exporter.export(snapshot: malformed, to: file) }
        #expect(try Data(contentsOf: file) == previous)

        let directory = harness.root.appendingPathComponent("directory.png", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let sentinel = directory.appendingPathComponent("previous")
        try previous.write(to: sentinel)
        #expect(throws: (any Error).self) { try exporter.export(snapshot: snapshot, to: directory) }
        #expect(try Data(contentsOf: sentinel) == previous)

        try harness.fill(harness.layerID, color: .black)
        try exporter.export(snapshot: harness.snapshot(harness.layerID), to: file)
        let replacement = try Data(contentsOf: file)
        #expect(replacement != previous)
        #expect(CGImageSourceCreateWithData(replacement as CFData, nil) != nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: harness.root.path).sorted() == ["directory.png", "previous.png"])
    }
}
