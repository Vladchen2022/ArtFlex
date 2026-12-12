import AppKit
import Foundation
import Metal
import Testing
@testable import ArtFlex

/// Opt-in wall-clock run. The normal suite exercises the same path for a
/// short deterministic trace. This measures actual Metal work, not display latency.
@MainActor
struct PaintContinuityTests {
    @Test func sustainedStrokesStayEditable() async throws {
        _ = NSApplication.shared
        let seconds = max(0, Int(ProcessInfo.processInfo.environment["ARTFLEX_PAINT_SOAK_SECONDS"] ?? "") ?? 0)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("PaintContinuity-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let side = seconds > 0 ? 2048 : 256
        let store = WorkspaceStore()
        store.updateDocument {
            $0.canvasSize = .init(width: side, height: side)
            $0.colorStandard = .highPrecision
        }
        let metal = try #require(MetalDeviceContext())
        let bootstrap = try AppBootstrap(workspaceStore: store, metalContext: metal,
            layerSurfaceStore: .init(usesSparseStorage: true),
            persistenceRecoveryRootURL: root.appendingPathComponent("Recovery"))
        let vm = WorkspaceViewModel(bootstrap: bootstrap, installsZoomKeyboardMonitor: false)
        let id = vm.workspace.document.activeLayerID
        let surface = try #require(bootstrap.layerSurfaceStore.surfaceID(for: id))
        vm.selectTool(.brush)
        vm.setBrushSize(22)
        vm.setSelectedColor(.init(red: 0.73, green: 0.21, blue: 0.36, alpha: 1))
        let start = ContinuousClock.now
        let end = start.advanced(by: .seconds(seconds))
        var index = 0
        var reportAt = 0
        var durations: [Double] = []
        repeat {
            let tick = DispatchTime.now().uptimeNanoseconds
            try autoreleasepool {
                let x = Double(32 + (index * 29) % (side - 172))
                let y = Double(32 + (index * 53) % (side - 94))
                vm.selectTool(index % 11 == 6 ? .eraser : index % 11 == 8 ? .smudge : .brush)
                vm.beginStrokeIfNeeded(paintVariationSeed: UInt32(truncatingIfNeeded: index))
                for packet in 0..<4 {
                    var samples: [CanvasStrokeSample] = []
                    for n in 0..<4 {
                        let i = Double(packet * 4 + n)
                        samples.append(.init(location: .init(x: x + i * 6, y: y + sin(i / 3) * 15),
                                             pressure: Float(0.25 + i / 24)))
                    }
                    vm.applyStroke(samples: samples)
                    if packet == 1 {
                        let command = try #require(metal.commandQueue.makeCommandBuffer())
                        _ = vm.flushPendingBrushWork(into: command)
                        command.commit()
                    }
                }
                vm.endStroke()
                try vm.requireCommittedBrush(reason: "paint.continuity")
                try #require(!vm.hasPendingBrushEdits)
                if index % 83 == 0 {
                    func sample() throws -> RGBAColor {
                        let texture = try #require(bootstrap.layerSurfaceStore.readTexture(for: surface))
                        return try bootstrap.textureSerializer.samplePixel(texture: texture, x: Int(x), y: Int(y))
                    }
                    let painted = try sample()
                    let historyID = bootstrap.historyController.currentStateID
                    vm.undo()
                    try #require(bootstrap.historyController.currentStateID != historyID)
                    vm.redo()
                    try #require(bootstrap.historyController.currentStateID == historyID)
                    try #require(try sample() == painted)
                }
            }
            index += 1
            durations.append(Double(DispatchTime.now().uptimeNanoseconds - tick) / 1_000_000)
            let elapsed = Int(start.duration(to: .now).components.seconds)
            if seconds > 0 && (elapsed >= reportAt || .now >= end) {
                let timing = try #require(PerformanceDistribution(durations))
                print("PAINT_SOAK seconds=\(elapsed) strokes=\(index) footprint=\(currentPhysFootprintBytes()) gpu=\(metal.device.currentAllocatedSize) history=\(bootstrap.historyController.residentByteCount) median_ms=\(timing.median) p95_ms=\(timing.p95)")
                reportAt = elapsed + 60
                durations.removeAll(keepingCapacity: true)
            }
            if seconds > 0 { try await Task.sleep(for: .milliseconds(160)) }
        } while index < 12 || .now < end
    }
}
