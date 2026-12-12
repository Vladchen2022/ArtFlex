import Foundation
import Testing
@testable import ArtFlex

/// Isolate document work from GPU rendering, then measure complete 4K file round trips.
@MainActor
struct DocumentScaleBenchmarkTests {
    @Test func largeDocumentOperations() throws {
        guard ProcessInfo.processInfo.environment["ARTFLEX_DOCUMENT_BENCH"] == "1" else { return }
        func measured<T>(_ operation: () throws -> T) rethrows -> (T, Double) {
            let start = DispatchTime.now().uptimeNanoseconds
            let result = try operation()
            return (result, Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
        }
        var document = ArtDocument.stageOneDefault()
        let target = document.addGroup()
        var deep = document
        for i in 0..<1024 {
            document.layers.append(LayerRecord(id: LayerID(), name: "L\(i)", parentID: target.id,
                isVisible: true, isLocked: false, locksTransparentPixels: false, opacity: 1))
            deep.layers.append(LayerRecord(id: LayerID(), name: "G\(i)", kind: .group, parentID: deep.layers.last?.id,
                isVisible: true, isLocked: false, locksTransparentPixels: false, opacity: 1))
        }
        let destination = document.addGroup()
        let ids = Set(document.layers.suffix(1025).dropLast().map(\.id))
        for index in 0...6 {
            var copy = document, nested = deep
            let (changed, move) = measured { copy.setParent(ids, groupID: destination.id) }
            let (included, subset) = measured { LayerSubsetImport.includedLayerIDs(in: document, selected: ids) }
            let (_, normalize) = measured { nested.normalizeLayerHierarchy() }
            #expect(changed && copy.childLayers(of: destination.id).count == 1024)
            #expect(included == ids.union([target.id]))
            #expect(nested == deep)
            print("DOCUMENT_BENCH \(index) move \(move) subset \(subset) normalize \(normalize)")
        }
        let metal = try #require(MetalDeviceContext())
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var workspace = WorkspaceState.stageOneDefault
        workspace.document.canvasSize = .init(width: 4096, height: 4096)
        workspace.document.colorStandard = .highPrecision
        let store = StageOneLayerSurfaceStore(usesSparseStorage: true)
        store.prepareTextures(for: workspace.document, metal: metal)
        let serializer = LayerTextureSerializer(metalContext: metal)
        let controller = PersistenceController(workspaceStore: WorkspaceStore(state: workspace), layerSurfaceStore: store,
            serializer: serializer, recoveryRootURL: root.appendingPathComponent("recovery"))
        let id = try #require(store.surfaceID(for: workspace.document.activeLayerID))
        let region = PixelRegion(originX: 511, originY: 511, width: 2, height: 2)
        let texture = try #require(store.writableTexture(for: id, region: region))
        try serializer.restore(snapshot: .init(width: 2, height: 2, bytesPerRow: 16, pixelData: Data(repeating: 57, count: 32),
            encoding: ArtPixelFormat.rgba16Float.encoding), into: texture, destinationX: 511, destinationY: 511)
        let expected = try controller.captureProjectPayload().package.layerSnapshots
        for index in 0...6 {
            let url = root.appendingPathComponent("\(index).artflex")
            let (saved, save) = try measured {
                let capture = try controller.enqueueProjectCapture(formalDestination: url).waitUntilReady()
                return try controller.writeTiledCapture(capture, to: url, recordsVersionBackup: false)
            }
            let (opened, open) = try measured { try controller.openProject(from: url) }
            #expect(opened.layerSnapshots == expected)
            print("ROUNDTRIP_BENCH \(index) save \(save) open \(open) read \(saved.tileWork?.pixelBytesRead ?? -1)")
        }
    }
}
