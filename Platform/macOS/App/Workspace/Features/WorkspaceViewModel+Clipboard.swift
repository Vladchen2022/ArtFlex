import AppKit
@preconcurrency import Metal

extension WorkspaceViewModel {
    func copyPixels() {
        guard !isTransformingSelection else {
            showStatus(.init(kind: .info, message: "请先应用或取消变形"))
            return
        }

        guard finishBrushWorkBeforePixelEdit(reason: "copyPixels") else { return }

        guard let texture = activeLayerTextureForPixelClipboard(requireEditableLayer: false) else {
            return
        }

        do {
            guard let payload = try makePixelClipboardPayload(
                from: texture,
                selectionShape: workspace.selection.committedShape,
                canvasSize: workspace.document.canvasSize
            ) else {
                showStatus(.init(kind: .info, message: "当前图层没有可复制的像素"))
                return
            }

            bootstrap.pixelClipboardController.store(payload)
            showStatus(.init(kind: .success, message: "已复制像素"))
        } catch {
            showStatus(.init(kind: .error, message: error.localizedDescription))
        }
    }

    func copyMergedPixels() {
        guard !isTransformingSelection else {
            showStatus(.init(kind: .info, message: "请先应用或取消变形"))
            return
        }

        guard finishBrushWorkBeforePixelEdit(reason: "copyMergedPixels") else { return }
        let visible = VisibleLayerStack(workspace.document)
        guard visible.layers.contains(where: { (visible.states[$0.id]?.opacity ?? 0) > 0 }) else {
            showStatus(.init(kind: .info, message: "当前没有可合并拷贝的可见图层"))
            return
        }

        do {
            let compositeTexture = try makeVisibleCompositeTexture()
            guard let payload = try makePixelClipboardPayload(
                from: compositeTexture,
                selectionShape: workspace.selection.committedShape,
                canvasSize: workspace.document.canvasSize
            ) else {
                showStatus(.init(kind: .info, message: "选取范围内没有可复制的像素"))
                return
            }

            bootstrap.pixelClipboardController.store(payload)
            showStatus(
                .init(
                    kind: .success,
                    message: workspace.selection.committedShape == nil
                        ? "已合并拷贝所有可见图层"
                        : "已合并拷贝选区内的可见图层"
                )
            )
        } catch {
            showStatus(.init(kind: .error, message: error.localizedDescription))
        }
    }

    func cutPixels() {
        guard !isTransformingSelection else {
            showStatus(.init(kind: .info, message: "请先应用或取消变形"))
            return
        }

        guard finishBrushWorkBeforePixelEdit(reason: "cutPixels") else { return }

        guard let texture = activeLayerTextureForPixelClipboard(requireEditableLayer: true) else {
            return
        }

        do {
            guard let payload = try makePixelClipboardPayload(
                from: texture,
                selectionShape: workspace.selection.committedShape,
                canvasSize: workspace.document.canvasSize
            ) else {
                showStatus(.init(kind: .info, message: "当前图层没有可剪切的像素"))
                return
            }

            let selected = workspace.selection.committedShape
            let affected = selected ?? SelectionShape(kind: .rectangle, bounds: .init(
                origin: .init(x: Double(payload.originX), y: Double(payload.originY)),
                size: .init(x: Double(payload.snapshot.width), y: Double(payload.snapshot.height))), pathPoints: [])
            guard applyPixelOperation(to: affected, operation: .clear,
                historyOperationKind: selected == nil ? "pixel.cut" : "selection.cut",
                successMessage: "已剪切像素") else { return }
            bootstrap.pixelClipboardController.store(payload)
        } catch {
            showStatus(.init(kind: .error, message: error.localizedDescription))
        }
    }

    func pastePixels() {
        guard !isTransformingSelection else {
            showStatus(.init(kind: .info, message: "请先应用或取消变形"))
            return
        }

        guard finishBrushWorkBeforePixelEdit(reason: "pastePixels") else { return }

        guard let payload = bootstrap.pixelClipboardController.preferredPayload() else {
            showStatus(.init(kind: .info, message: "剪贴板中没有可粘贴的像素"))
            return
        }

        _ = insertPixelPayloadAsNewLayer(
            payload,
            named: "粘贴图层",
            historyOperationKind: "pixel.paste",
            successMessage: "已粘贴为新图层",
            outsideCanvasMessage: "粘贴内容超出当前画布",
            additionalHistoryOperationKinds: ["pixelClipboard"]
        )
    }

    @discardableResult
    func importDroppedCanvasImage(
        from url: URL,
        centeredAt center: CanvasPoint
    ) -> Bool {
        guard let image = NSImage(contentsOf: url) else {
            showStatus(.init(kind: .error, message: "无法读取拖入的图片"))
            return false
        }
        let fileName = url.deletingPathExtension().lastPathComponent
        return importDroppedCanvasImage(
            from: image,
            centeredAt: center,
            layerName: fileName.isEmpty ? "导入图像" : fileName
        )
    }

    @discardableResult
    func importDroppedCanvasImage(
        from image: NSImage,
        centeredAt center: CanvasPoint,
        layerName: String = "导入图像"
    ) -> Bool {
        guard !isTransformingSelection else {
            showStatus(.init(kind: .info, message: "请先应用或取消变形"))
            return false
        }

        guard finishBrushWorkBeforePixelEdit(reason: "importDroppedCanvasImage") else { return false }

        guard let payload = bootstrap.pixelClipboardController.canvasImportPayload(
            from: image,
            fittingWithin: workspace.document.canvasSize,
            centeredAt: center, preservesWideGamut: workspace.document.colorStandard.pixelFormat == .rgba16Float
        ) else {
            showStatus(.init(kind: .error, message: "无法读取拖入的图片"))
            return false
        }

        return insertPixelPayloadAsNewLayer(
            payload,
            named: layerName,
            historyOperationKind: "pixel.importDroppedImage",
            successMessage: "已将图片导入为新图层",
            outsideCanvasMessage: "拖入位置在画布外"
        )
    }

    @discardableResult
    private func insertPixelPayloadAsNewLayer(
        _ payload: PixelClipboardPayload,
        named layerName: String,
        historyOperationKind: String,
        successMessage: String,
        outsideCanvasMessage: String,
        additionalHistoryOperationKinds: [String] = []
    ) -> Bool {
        guard let placement = clippedPlacement(
            for: payload,
            destinationCanvasSize: workspace.document.canvasSize
        ) else {
            showStatus(.init(kind: .info, message: outsideCanvasMessage))
            return false
        }
        guard ensureDocumentResourceBudget(
            additionalPaintLayers: 1,
            action: "导入为新图层"
        ) else { return false }

        do {
            let prepared = try prepareLayerDocument()
            let insertionIndex = min((prepared.document.layers.firstIndex(where: { $0.id == prepared.document.activeLayerID })
                ?? (prepared.document.layers.count - 1)) + 1, prepared.document.layers.count)
            let createdLayerID = try prepared.addLayer(named: layerName)
            _ = prepared.document.moveLayer(createdLayerID, toIndex: insertionIndex)
            let texture = try prepared.writableTexture(for: createdLayerID)
            try bootstrap.textureSerializer.restore(snapshot: placement.snapshot, into: texture,
                destinationX: placement.destinationX, destinationY: placement.destinationY)
            guard checkpointHistoryIfPossible(operationKind: historyOperationKind, topologyOperation: true,
                additionalOperationKinds: additionalHistoryOperationKinds,
                captureMode: .topologyDelta(changedLayerIDs: [])) else { return false }
            publishLayerDocument(prepared)
            refresh(invalidatedLayerIDs: [createdLayerID])
            noteCanvasContentChanged(changedLayerIDs: [createdLayerID])
            recordDrawingActivityIfNeeded()
            showStatus(.init(kind: .success, message: successMessage))
            return true
        } catch {
            showStatus(.init(kind: .error, message: error.localizedDescription))
            return false
        }
    }

    private func activeLayerTextureForPixelClipboard(
        requireEditableLayer: Bool
    ) -> MTLTexture? {
        let layerID: LayerID
        if requireEditableLayer {
            guard let editableLayerID = bootstrap.interactionController.activeEditableLayerID() else {
                showStatus(.init(kind: .info, message: "当前图层已锁定"))
                return nil
            }
            layerID = editableLayerID
        } else {
            layerID = workspace.document.activeLayerID
        }

        guard
            let surfaceID = bootstrap.layerSurfaceStore.surfaceID(for: layerID),
            let texture = bootstrap.layerSurfaceStore.readTexture(for: surfaceID)
        else {
            showStatus(.init(kind: .error, message: "无法访问当前图层"))
            return nil
        }

        return texture
    }

    private func makePixelClipboardPayload(
        from texture: MTLTexture,
        selectionShape: SelectionShape?,
        canvasSize: CanvasSize
    ) throws -> PixelClipboardPayload? {
        if let selectionShape {
            let clampedSelection = selectionShape.clamped(to: canvasSize)
            let minX = max(Int(clampedSelection.bounds.minX.rounded(.down)), 0)
            let minY = max(Int(clampedSelection.bounds.minY.rounded(.down)), 0)
            let maxX = min(Int(clampedSelection.bounds.maxX.rounded(.up)), texture.width)
            let maxY = min(Int(clampedSelection.bounds.maxY.rounded(.up)), texture.height)
            guard minX < maxX, minY < maxY else {
                return nil
            }

            let selectionMask = SelectionMaskRasterizer.selectionMaskRegion(
                for: clampedSelection,
                canvasSize: canvasSize,
                originX: minX,
                originY: minY,
                width: maxX - minX,
                height: maxY - minY
            )
            let boundedSnapshot = try bootstrap.textureSerializer.snapshot(
                texture: texture,
                originX: minX,
                originY: minY,
                width: maxX - minX,
                height: maxY - minY
            )
            let maskedSnapshot = try SelectionSnapshotCompositor.composite(
                overlay: boundedSnapshot,
                using: selectionMask
            )
            guard let trimmedSnapshot = Self.trimmedSnapshot(maskedSnapshot) else {
                return nil
            }

            return PixelClipboardPayload(
                snapshot: trimmedSnapshot.snapshot,
                originX: minX + trimmedSnapshot.offsetX,
                originY: minY + trimmedSnapshot.offsetY,
                sourceCanvasSize: canvasSize
            )
        }

        let fullSnapshot = try bootstrap.textureSerializer.snapshot(texture: texture)
        guard let opaqueBounds = Self.opaqueBounds(in: fullSnapshot) else {
            return nil
        }

        return PixelClipboardPayload(
            snapshot: Self.cropSnapshot(
                fullSnapshot,
                originX: opaqueBounds.originX,
                originY: opaqueBounds.originY,
                width: opaqueBounds.width,
                height: opaqueBounds.height
            ),
            originX: opaqueBounds.originX,
            originY: opaqueBounds.originY,
            sourceCanvasSize: canvasSize
        )
    }

    private func clippedPlacement(
        for payload: PixelClipboardPayload,
        destinationCanvasSize: CanvasSize
    ) -> (snapshot: LayerTextureSnapshot, destinationX: Int, destinationY: Int)? {
        guard let converted = try? payload.snapshot.converted(to: workspace.document.colorStandard.pixelFormat.encoding) else { return nil }
        let destinationMinX = max(0, payload.originX)
        let destinationMinY = max(0, payload.originY)
        let destinationMaxX = min(destinationCanvasSize.width, payload.originX + payload.snapshot.width)
        let destinationMaxY = min(destinationCanvasSize.height, payload.originY + payload.snapshot.height)

        guard destinationMinX < destinationMaxX, destinationMinY < destinationMaxY else {
            return nil
        }

        let sourceOffsetX = destinationMinX - payload.originX
        let sourceOffsetY = destinationMinY - payload.originY
        let clippedWidth = destinationMaxX - destinationMinX
        let clippedHeight = destinationMaxY - destinationMinY

        return (
            snapshot: Self.cropSnapshot(
                converted,
                originX: sourceOffsetX,
                originY: sourceOffsetY,
                width: clippedWidth,
                height: clippedHeight
            ),
            destinationX: destinationMinX,
            destinationY: destinationMinY
        )
    }

    private static func trimmedSnapshot(
        _ snapshot: LayerTextureSnapshot
    ) -> (snapshot: LayerTextureSnapshot, offsetX: Int, offsetY: Int)? {
        guard let bounds = opaqueBounds(in: snapshot) else {
            return nil
        }

        return (
            snapshot: cropSnapshot(
                snapshot,
                originX: bounds.originX,
                originY: bounds.originY,
                width: bounds.width,
                height: bounds.height
            ),
            offsetX: bounds.originX,
            offsetY: bounds.originY
        )
    }

    private static func opaqueBounds(
        in snapshot: LayerTextureSnapshot
    ) -> (originX: Int, originY: Int, width: Int, height: Int)? {
        let width = snapshot.width
        let height = snapshot.height
        guard width > 0, height > 0 else {
            return nil
        }

        var minX = width
        var minY = height
        var maxX = -1
        var maxY = -1

        snapshot.pixelData.withUnsafeBytes { rawBuffer in
            for y in 0..<height {
                let rowStart = y * snapshot.bytesPerRow
                for x in 0..<width {
                    let color = CanvasPixelCodec.read(rawBuffer, offset: rowStart + x * snapshot.encoding.bytesPerPixel, encoding: snapshot.encoding)
                    guard color.alpha > 0 else { continue }
                    minX = min(minX, x)
                    minY = min(minY, y)
                    maxX = max(maxX, x)
                    maxY = max(maxY, y)
                }
            }
        }

        guard maxX >= minX, maxY >= minY else {
            return nil
        }

        return (
            originX: minX,
            originY: minY,
            width: (maxX - minX) + 1,
            height: (maxY - minY) + 1
        )
    }

    private static func cropSnapshot(
        _ snapshot: LayerTextureSnapshot,
        originX: Int,
        originY: Int,
        width: Int,
        height: Int
    ) -> LayerTextureSnapshot {
        let bytesPerPixel = snapshot.encoding.bytesPerPixel
        let croppedBytesPerRow = width * bytesPerPixel
        var croppedBytes = [UInt8](repeating: 0, count: croppedBytesPerRow * height)

        snapshot.pixelData.withUnsafeBytes { rawBuffer in
            let sourceBytes = rawBuffer.bindMemory(to: UInt8.self)
            for localY in 0..<height {
                let sourceOffset = (originY + localY) * snapshot.bytesPerRow + (originX * bytesPerPixel)
                let destinationOffset = localY * croppedBytesPerRow
                for localX in 0..<croppedBytesPerRow {
                    croppedBytes[destinationOffset + localX] = sourceBytes[sourceOffset + localX]
                }
            }
        }

        return LayerTextureSnapshot(
            width: width,
            height: height,
            bytesPerRow: croppedBytesPerRow,
            pixelData: Data(croppedBytes), encoding: snapshot.encoding
        )
    }
}
