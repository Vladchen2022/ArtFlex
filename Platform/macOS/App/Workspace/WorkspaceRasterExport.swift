import Foundation
import CoreGraphics
import Combine
@preconcurrency import Metal

@MainActor
final class WorkspaceRasterExport: ObservableObject {
    private let workspaceStore: WorkspaceStore
    private let textureSerializer: LayerTextureSerializer
    private let filePanelService: FilePanelService
    private let commandQueue: MTLCommandQueue
    private let composites: WorkspaceComposites
    private let rasterExporter: RasterExporter
    private let layerContentBoundsDetector: LayerContentBoundsDetector
    private let generation: () -> UInt64
    private let revision: () -> UInt64
    private let presentationChanged: () -> Void
    private let showStatus: (WorkspaceStatus) -> Void

    init(
        workspaceStore: WorkspaceStore,
        textureSerializer: LayerTextureSerializer,
        filePanelService: FilePanelService,
        commandQueue: MTLCommandQueue,
        composites: WorkspaceComposites,
        rasterExporter: RasterExporter,
        layerContentBoundsDetector: LayerContentBoundsDetector,
        generation: @escaping () -> UInt64,
        revision: @escaping () -> UInt64,
        presentationChanged: @escaping () -> Void,
        showStatus: @escaping (WorkspaceStatus) -> Void
    ) {
        self.workspaceStore = workspaceStore
        self.textureSerializer = textureSerializer
        self.filePanelService = filePanelService
        self.commandQueue = commandQueue
        self.composites = composites
        self.rasterExporter = rasterExporter
        self.layerContentBoundsDetector = layerContentBoundsDetector
        self.generation = generation
        self.revision = revision
        self.presentationChanged = presentationChanged
        self.showStatus = showStatus
    }

    var workspace: WorkspaceState { workspaceStore.state }
    private var previewVersion: (generation: UInt64, revision: UInt64)?
    @Published private(set) var isRasterExportSheetPresented = false {
        willSet { if newValue != isRasterExportSheetPresented { presentationChanged() } }
    }
    @Published private(set) var isRasterExporting = false
    @Published private(set) var rasterExportSourceBounds: RasterExportPixelBounds?
    @Published private(set) var isPreparingRasterExportBounds = false
    @Published private(set) var rasterExportBoundsError: String?
    @Published private(set) var rasterExportError: String?
    private var rasterExportPreviewTexture: MTLTexture?
    private var rasterExportPreviewCancellation: WorkCancellation?
    private let rasterPreviewStore = RasterPreviewStore()
    private var rasterExportTask: Task<Void, Never>?
    private var rasterExportCancellation: WorkCancellation?
    @Published private(set) var isRasterExportCancelling = false
    func cancelRasterExportJob() {
        guard let rasterExportCancellation else { return }
        rasterExportCancellation.cancel()
        isRasterExportCancelling = true
    }
    private var rasterExportBoundsRequest: UUID?

    func presentRasterExportSheet() {
        guard !isRasterExportSheetPresented else { return }
        rasterExportError = nil
        isRasterExportSheetPresented = true
        prepareRasterExportSourceBounds()
    }

    func dismissRasterExportSheet() {
        guard !isRasterExporting else { return }
        isRasterExportSheetPresented = false
        finishRasterExportPresentation()
    }

    func clearPreview() {
        rasterExportPreviewCancellation?.cancel()
        rasterExportPreviewTexture = nil
        previewVersion = nil
        Task { await rasterPreviewStore.clear() }
    }

    func finishRasterExportPresentation() {
        clearPreview()
        guard !isRasterExporting else { return }
        rasterExportBoundsRequest = nil
        rasterExportSourceBounds = nil
        isPreparingRasterExportBounds = false
        rasterExportBoundsError = nil
    }

    private func prepareRasterExportSourceBounds() {
        rasterExportSourceBounds = nil
        rasterExportBoundsError = nil
        isPreparingRasterExportBounds = true
        let request = UUID()
        rasterExportBoundsRequest = request
        let sourceVersion = (generation(), revision())
        do {
            let composite = try composites.submitComposite(document: workspaceStore.state.document, includesLiveBrushContent: true)
            let detector = WorkspaceUncheckedBox(layerContentBoundsDetector)
            let queue = WorkspaceUncheckedBox(commandQueue)
            Task { [weak self] in
                let detected = await Task.detached(priority: .utility) {
                    Result { try detector.value.detect(texture: composite.completedTexture(), commandQueue: queue.value) }
                }.value
                guard let self, self.rasterExportBoundsRequest == request,
                      self.isRasterExportSheetPresented else { return }
                self.isPreparingRasterExportBounds = false
                guard sourceVersion == (self.generation(), self.revision()) else {
                    self.rasterExportBoundsError = "画布已变化，请关闭后重新打开导出窗口"
                    return
                }
                do {
                    switch try detected.get() {
                    case .bounds(let bounds):
                        self.rasterExportSourceBounds = RasterExportPixelBounds(
                            originX: max(0, Int(floor(bounds.minX))),
                            originY: max(0, Int(floor(bounds.minY))),
                            width: max(1, Int(ceil(bounds.maxX)) - Int(floor(bounds.minX))),
                            height: max(1, Int(ceil(bounds.maxY)) - Int(floor(bounds.minY)))
                        )
                    case .empty:
                        self.rasterExportBoundsError = RasterExportError.noVisibleContent.localizedDescription
                    }
                } catch {
                    self.rasterExportBoundsError = error.localizedDescription
                }
            }
        } catch {
            isPreparingRasterExportBounds = false
            rasterExportBoundsError = error.localizedDescription
        }
    }

    func rasterExportValidationMessage(options: RasterExportOptions) -> String? {
        do {
            try options.validate()
            let size = workspace.document.canvasSize
            let bounds: RasterExportPixelBounds
            if options.scope == .visibleContent {
                if isPreparingRasterExportBounds { return "正在计算可见内容边界…" }
                if let error = rasterExportBoundsError { return error }
                guard let source = rasterExportSourceBounds else {
                    return "可见内容边界尚未准备好，请重新打开导出窗口"
                }
                bounds = source
            } else {
                bounds = .init(originX: 0, originY: 0, width: size.width, height: size.height)
            }
            try rasterExporter.validateOutput(
                canvasWidth: size.width, canvasHeight: size.height, sourceBounds: bounds, options: options
            )
            return nil
        } catch { return error.localizedDescription }
    }

    func exportRaster(options: RasterExportOptions) {
        guard isRasterExportSheetPresented, !isRasterExporting else { return }
        if let error = rasterExportValidationMessage(options: options) {
            rasterExportError = error
            return
        }
        rasterExportError = nil
        // Busy includes destination selection, preventing duplicate panels and document replacement.
        isRasterExporting = true
        let sourceVersion = (generation(), revision())
        filePanelService.presentRasterExportPanel(
            defaultName: workspace.document.metadata.name,
            format: options.format
        ) { [weak self] url in
            guard let self else { return }
            guard let url else {
                self.isRasterExporting = false
                return
            }
            guard sourceVersion == (self.generation(), self.revision()) else {
                self.isRasterExporting = false
                self.rasterExportError = "画布已变化，请重新打开导出窗口"
                return
            }
            self.performRasterExport(options: options, to: url)
        }
    }

    private func performRasterExport(options: RasterExportOptions, to url: URL) {
        let cancellation = WorkCancellation()
        rasterExportCancellation = cancellation
        isRasterExportCancelling = false
        let exporter = rasterExporter
        showStatus(.init(kind: .info, message: "正在导出…"))
        rasterExportTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let composite: CanvasCompositeSubmission
            do {
                // Same visible-layer plan as recording; include the most recent adjustable stroke
                // without forcing a synchronous history commit merely to export an image.
                composite = try self.composites.submitComposite(
                    document: self.workspaceStore.state.document, includesLiveBrushContent: true
                )
            } catch {
                self.rasterExportTask = nil
                self.isRasterExporting = false
                self.rasterExportCancellation = nil
                self.isRasterExportCancelling = false
                self.rasterExportError = error is CancellationError ? nil : error.localizedDescription
                self.showStatus(.init(kind: error is CancellationError ? .info : .error, message: error is CancellationError ? "已取消导出，目标文件保持不变" : error.localizedDescription))
                return
            }

            let serializer = WorkspaceUncheckedBox(self.textureSerializer)
            let exportResult = await Task.detached(priority: .userInitiated) {
                Result {
                    try cancellation.check()
                    let snapshot = try serializer.value.snapshot(texture: composite.completedTexture())
                    return try exporter.export(
                        snapshot: snapshot,
                        options: options,
                        to: url, cancellation: cancellation
                    )
                }
            }.value

            self.rasterExportTask = nil
            self.isRasterExporting = false
            self.rasterExportCancellation = nil
            self.isRasterExportCancelling = false
            do {
                let result = try exportResult.get()
                self.isRasterExportSheetPresented = false
                self.finishRasterExportPresentation()
                self.showStatus(.init(
                    kind: .success,
                    message: "已导出 \(options.format.rawValue.uppercased())：\(result.pixelWidth)×\(result.pixelHeight)"
                ))
            } catch {
                self.rasterExportError = error is CancellationError ? nil : error.localizedDescription
                self.showStatus(.init(kind: error is CancellationError ? .info : .error, message: error is CancellationError ? "已取消导出，目标文件保持不变" : error.localizedDescription))
            }
        }
    }

    func rasterExportPreview(options: RasterExportOptions) async -> CGImage? {
        guard isRasterExportSheetPresented else { return nil }
        let version = (generation(), revision())
        rasterExportPreviewCancellation?.cancel()
        let token = WorkCancellation()
        rasterExportPreviewCancellation = token
        if rasterExportPreviewTexture == nil || previewVersion.map({ $0 != version }) == true {
            previewVersion = version
            rasterExportPreviewTexture = try? composites.makeVisibleCompositeTexture(waitUntilCompleted: false, includesLiveBrushContent: true)
        }
        guard let texture = rasterExportPreviewTexture else { return nil }
        let image = await withTaskCancellationHandler {
            await rasterPreviewStore.image(texture: WorkspaceUncheckedBox(texture),
                serializer: WorkspaceUncheckedBox(textureSerializer), exporter: rasterExporter,
                options: options, cancellation: token)
        } onCancel: { token.cancel() }
        guard !token.isCancelled, isRasterExportSheetPresented,
              version == (generation(), revision()) else { return nil }
        return image
    }

}
