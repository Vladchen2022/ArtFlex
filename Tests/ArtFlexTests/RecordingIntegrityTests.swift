import AVFoundation
import Foundation
import ImageIO
import Testing
@testable import ArtFlex

@MainActor
struct RecordingIntegrityTests {
    @Test func firstSaveFindsTheOriginalRecordingEvenAfterClosingTheDocument() async throws {
        let h = try ConvenienceHarness()
        defer { h.cleanUp() }
        let suite = "ArtFlex-Recording-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func newRecorder() -> TimelapseRecorderController {
            TimelapseRecorderController(workspaceStore: h.bootstrap.workspaceStore,
                serializer: h.bootstrap.textureSerializer,
                defaults: defaults)
        }
        let recorder = newRecorder()
        recorder.captureComposite = h.vm.timelapseRecorder.captureComposite
        recorder.outputDirectory = h.root
        let original = try recorder.startRecording(documentName: "未命名")
        recorder.stopRecording()
        try await waitForWriter(recorder)
        try #require(recorder.savedFrameCount == 1)
        let project = h.root.appendingPathComponent("速写.artflex")
        recorder.syncCurrentDocument(documentName: "速写", documentFileURL: project)
        #expect(recorder.currentSessionDirectory?.path == original.path)
        #expect(recorder.canExportVideo)

        let reopened = newRecorder()
        reopened.outputDirectory = h.root
        reopened.syncCurrentDocument(documentName: "速写", documentFileURL: project)
        #expect(reopened.currentSessionDirectory?.path == original.path)
        #expect(reopened.canExportVideo)
        let copy = h.root.appendingPathComponent("副本.artflex")
        reopened.syncCurrentDocument(documentName: "副本", documentFileURL: copy)
        #expect(reopened.savedFrameCount == 0)
    }

    @Test func aFailedFirstCaptureIsReportedToTheStartCommand() throws {
        let h = try ConvenienceHarness()
        defer { h.cleanUp() }
        let recorder = h.vm.timelapseRecorder
        recorder.outputDirectory = h.root
        h.vm.addMaskToActiveLayer(revealsAll: false)
        h.bootstrap.layerSurfaceStore.removeMaskTexture(for: h.layerID)
        #expect(throws: (any Error).self) { try recorder.startRecording(documentName: "蒙版") }
        #expect(!recorder.isRecording)
        #expect(recorder.savedFrameCount == 0)
        #expect(recorder.pendingJobCount == 0)
    }

    @Test func onlyRegularNumberedFramesCountAsVideoInput() throws {
        let h = try ConvenienceHarness()
        defer { h.cleanUp() }
        let recorder = h.vm.timelapseRecorder
        recorder.outputDirectory = h.root
        recorder.syncCurrentDocument(documentName: "图")
        let session = try #require(recorder.currentSessionDirectory)
        try FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)
        try Data().write(to: session.appendingPathComponent("frame_000001.jpg"))
        try Data().write(to: session.appendingPathComponent("frame_notes.png"))
        try FileManager.default.createDirectory(at: session.appendingPathComponent("frame_000002.png"),
                                                withIntermediateDirectories: false)
        recorder.outputDirectory = nil
        recorder.outputDirectory = h.root
        #expect(recorder.savedFrameCount == 1)
        for name in ["frame_999999.png", "frame_1000000.png", "frame_8.png"] {
            try Data().write(to: session.appendingPathComponent(name))
        }
        #expect(try TimelapseRecorderController.sortedFrames(in: session).map(\.index) == [1, 8, 999999, 1000000])
    }

    @Test func recordedHighPrecisionPixelsMatchThePNGExport() async throws {
        let h = try ConvenienceHarness(colorStandard: .highPrecision)
        defer { h.cleanUp() }
        let recorder = h.vm.timelapseRecorder
        recorder.outputDirectory = h.root
        recorder.resolutionScale = .full
        recorder.frameFormat = .png
        for layer in h.vm.workspace.document.paintLayers where layer.id != h.layerID {
            if layer.isVisible { h.vm.setLayerVisibility(layer.id, isVisible: false) }
        }
        try h.fill(h.layerID, color: .init(red: 0.17, green: 0.56, blue: 0.263, alpha: 0.89))
        let session = try recorder.startRecording(documentName: "半透明")
        recorder.stopRecording()
        try await waitForWriter(recorder)
        let expected = h.root.appendingPathComponent("export.png")
        try h.vm.exportPNG(to: expected)
        func pixels(_ url: URL) throws -> Data {
            let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
            let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
            return try #require(image.dataProvider?.data) as Data
        }
        let frame = try pixels(session.appendingPathComponent("frame_000000.png"))
        let exported = try pixels(expected)
        #expect(frame.prefix(4) == exported.prefix(4))
        #expect(frame == exported)
    }

    @Test func exportedMovieIsReadableAndSurvivesAFailedReexport() async throws {
        let h = try ConvenienceHarness()
        defer { h.cleanUp() }
        let recorder = h.vm.timelapseRecorder
        recorder.outputDirectory = h.root
        let session = try recorder.startRecording(documentName: "录像")
        recorder.stopRecording()
        try await waitForWriter(recorder)
        let movie = h.root.appendingPathComponent("画稿.mp4")
        func export() async -> Result<URL, Error> {
            await withCheckedContinuation { continuation in
                recorder.exportCurrentSessionVideo(to: movie, fps: 12, leadInSeconds: 0, tailHoldSeconds: 0) {
                    continuation.resume(returning: $0)
                }
            }
        }
        _ = try await export().get()
        let asset = AVURLAsset(url: movie)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        #expect(tracks.count == 1)
        let original = try Data(contentsOf: movie)
        try Data("损坏帧".utf8).write(to: session.appendingPathComponent("frame_1000000.png"))
        if case .success = await export() { Issue.record("损坏帧应阻止视频覆盖") }
        #expect(try Data(contentsOf: movie) == original)
    }

    private func waitForWriter(_ recorder: TimelapseRecorderController) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while recorder.isBusy && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(!recorder.isBusy)
    }
}
