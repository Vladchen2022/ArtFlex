import AppKit
import Testing
@testable import ArtFlex

@MainActor
struct LayerThumbnailPerformanceTests {
    @Test func coldLayerPreviews() async throws {
        guard ProcessInfo.processInfo.environment["ARTFLEX_DOCUMENT_BENCH"] == "1" else { return }
        _ = NSApplication.shared
        let metal = try #require(MetalDeviceContext())
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = WorkspaceStore()
        store.updateDocument { doc in
            doc.canvasSize = .init(width: 4096, height: 4096)
            doc.colorStandard = .highPrecision
            while doc.layers.count < 9 { _ = doc.addLayer() }
        }
        let surfaces = StageOneLayerSurfaceStore(usesSparseStorage: true)
        let bootstrap = try AppBootstrap(workspaceStore: store, metalContext: metal, layerSurfaceStore: surfaces,
            persistenceRecoveryRootURL: root)
        let vm = WorkspaceViewModel(bootstrap: bootstrap, installsZoomKeyboardMonitor: false)
        let document = store.state.document
        let source = document.layers[1].id
        try #require(surfaces.fillContentTexture(for: source, value: 1, metal: metal))
        for layer in document.layers.dropFirst(2) {
            try surfaces.shareLayerResources(from: source, to: layer.id, document: document)
        }
        for (index, layer) in document.layers.dropFirst().enumerated() {
            let start = DispatchTime.now().uptimeNanoseconds
            let image = await vm.loadLayerThumbnail(for: layer.id, maxDimension: 40)
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
            let result = try #require(image)
            #expect(result.width == 40 && result.height == 40)
            let bytes = try #require(result.dataProvider?.data)
            #expect((bytes as Data).allSatisfy { $0 == 255 })
            print("THUMBNAIL_BENCH \(index) preview \(elapsed)")
        }
    }
}
