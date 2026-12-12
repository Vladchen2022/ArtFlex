import AppKit
@preconcurrency import Metal

extension WorkspaceViewModel {
    func exportPNG() {
        let documentName = workspace.document.metadata.name
        bootstrap.filePanelService.presentPNGExportPanel(
            defaultName: documentName,
            completion: documentScopedFileSelection { owner, url in
                guard let url else { return }
                do {
                    try owner.exportPNG(to: url)
                    owner.showStatus(.init(kind: .success, message: "已导出 PNG：\(url.lastPathComponent)"))
                } catch { owner.showStatus(.init(kind: .error, message: error.localizedDescription)) }
            }
        )
    }

    func presentRasterExportSheet() {
        guard !isRasterExportSheetPresented, canBeginDocumentPersistence(action: "导出") else { return }
        rasterExport.presentRasterExportSheet()
    }

    func makeVisibleCompositeTexture() throws -> MTLTexture {
        try composites.makeVisibleCompositeTexture()
    }

    func makeVisibleCompositeSnapshot() throws -> LayerTextureSnapshot {
        try composites.makeVisibleCompositeSnapshot()
    }

    func exportPNG(to fileURL: URL) throws {
        _ = flushBrushEditingBoundary(reason: "exportPNG")
        let compositeTexture = try makeVisibleCompositeTexture()
        try bootstrap.pngExporter.export(texture: compositeTexture, to: fileURL)
    }
}
