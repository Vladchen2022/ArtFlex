import AppKit
@preconcurrency import Metal

extension WorkspaceViewModel {
    func applyLinearGradient(geometry: LinearGradientGeometry) {
        var submitted = false
        defer { if !submitted { deferredGradientAction = nil } }
        guard finishBrushWorkBeforePixelEdit(reason: "gradient.apply") else { return }
        guard let layerID = bootstrap.interactionController.activeEditableLayerID() else {
            showStatus(.init(kind: .info, message: "当前图层已锁定"))
            return
        }

        guard
            let texture = bootstrap.layerSurfaceStore.surfaceID(for: layerID).flatMap(bootstrap.layerSurfaceStore.readTexture(for:))
        else {
            showStatus(.init(kind: .error, message: "无法访问当前图层"))
            return
        }

        let pointA = geometry.pointA
        let pointB = geometry.pointB
        let pointC = geometry.pointC
        let vectorU = CanvasPoint(x: pointB.x - pointA.x, y: pointB.y - pointA.y)
        let vectorV = CanvasPoint(x: pointC.x - pointB.x, y: pointC.y - pointB.y)
        let determinant = (vectorU.x * vectorV.y) - (vectorU.y * vectorV.x)
        guard abs(determinant) > 0.0001 else {
            showStatus(.init(kind: .info, message: "渐变长度和宽度不能共线"))
            return
        }

        let pointD = geometry.pointD
        let minCanvasX = min(min(pointA.x, pointB.x), min(pointC.x, pointD.x))
        let minCanvasY = min(min(pointA.y, pointB.y), min(pointC.y, pointD.y))
        let maxCanvasX = max(max(pointA.x, pointB.x), max(pointC.x, pointD.x))
        let maxCanvasY = max(max(pointA.y, pointB.y), max(pointC.y, pointD.y))
        let minX = max(Int(floor(minCanvasX)), 0)
        let minY = max(Int(floor(minCanvasY)), 0)
        let maxX = min(Int(ceil(maxCanvasX)), texture.width)
        let maxY = min(Int(ceil(maxCanvasY)), texture.height)

        guard minX < maxX, minY < maxY else {
            showStatus(.init(kind: .info, message: "渐变区域为空"))
            return
        }

        guard let commandBuffer = bootstrap.metalContext.commandQueue.makeCommandBuffer() else {
            showStatus(.init(kind: .error, message: "无法创建渐变命令缓冲"))
            return
        }

        guard let resultTexture = makePixelEditTextureCopy(from: texture) else {
            showStatus(.init(kind: .error, message: "无法准备渐变，画布未改变"))
            return
        }
        let renderPassDescriptor = MTLRenderPassDescriptor()
        renderPassDescriptor.colorAttachments[0].texture = resultTexture
        renderPassDescriptor.colorAttachments[0].loadAction = .load
        renderPassDescriptor.colorAttachments[0].storeAction = .store

        let alphaLockTexture = layerTransparentPixelLockEnabled(layerID) ? texture : nil
        guard bootstrap.linearGradientRenderer.encode(
            into: renderPassDescriptor,
            commandBuffer: commandBuffer,
            canvasSize: workspace.document.canvasSize,
            pointA: pointA,
            pointB: pointB,
            pointC: pointC,
            transitionMidpoint: Float(geometry.transitionMidpoint),
            color: gradientPreviewColor,
            settings: gradientRenderSettings,
            paintJitterAmount: displayedPaintJitterAmount,
            paintContrastAmount: displayedPaintContrastAmount,
            distortionAmount: workspace.toolSession.brush.jitterAmount,
            selectionShape: workspace.selection.committedShape,
            alphaLockTexture: alphaLockTexture
        ) else {
            showStatus(.init(kind: .error, message: "无法生成渐变，画布未改变"))
            return
        }

        prepareGradientApplication(
            commandBuffer,
            layerID: layerID,
            sourceTexture: texture,
            resultTexture: resultTexture,
            tool: .linearGradient,
            successMessage: "已应用直线渐变",
            failureMessage: "无法完成直线渐变提交",
            geometry: .linear(geometry)
        )
        submitted = isApplyingGradientCommit || isPreparingDocumentEdit
    }

    func applyStraightLine(
        pointA: CanvasPoint,
        pointB: CanvasPoint,
        paintVariationSeed: UInt32? = nil
    ) -> Bool {
        guard let layerID = bootstrap.interactionController.activeEditableLayerID() else {
            showStatus(.init(kind: .info, message: "当前图层已锁定"))
            return false
        }

        guard checkpointHistoryIfPossible() else { return false }
        let resolvedToolSession = resolvedToolSessionForCanvasStrokes()

        let stroke = StrokeDescriptor(
            tool: .brush,
            color: resolvedToolSession.selectedColor,
            brush: resolvedToolSession.brush,
            points: [
                StrokePoint(x: pointA.x, y: pointA.y, pressure: 1),
                StrokePoint(x: pointB.x, y: pointB.y, pressure: 1)
            ],
            selectionShape: workspace.selection.committedShape,
            alphaLockEnabled: layerTransparentPixelLockEnabled(layerID),
            paintVariationSeed: paintVariationSeed ?? makePaintVariationSeed(),
            pigmentPalette: resolvedToolSession.activeOilPaintPalette
        )

        bootstrap.strokeEngine.beginStrokeIfNeeded(
            toolSession: ToolSessionState(
                activeTool: .brush,
                brush: resolvedToolSession.brush,
                selectedColor: resolvedToolSession.selectedColor
            ),
            layerID: layerID
        )
        bootstrap.strokeEngine.applyStroke(stroke, to: layerID)
        bootstrap.strokeEngine.endStroke()
        refresh(invalidatedLayerIDs: [layerID])
        noteCanvasContentChanged(changedLayerIDs: [layerID])
        recordDrawingActivityIfNeeded()
        showStatus(.init(kind: .success, message: "已应用直线"))
        return true
    }

    func applySectorGradient(geometry: SectorGradientGeometry) {
        var submitted = false
        defer { if !submitted { deferredGradientAction = nil } }
        guard finishBrushWorkBeforePixelEdit(reason: "gradient.apply") else { return }
        guard let layerID = bootstrap.interactionController.activeEditableLayerID() else {
            showStatus(.init(kind: .info, message: "当前图层已锁定"))
            return
        }

        guard
            let surfaceID = bootstrap.layerSurfaceStore.surfaceID(for: layerID),
            let texture = bootstrap.layerSurfaceStore.readTexture(for: surfaceID)
        else {
            showStatus(.init(kind: .error, message: "无法访问当前图层"))
            return
        }

        guard geometry.maxRadius > 1, geometry.pathPoints.count >= 3 else {
            showStatus(.init(kind: .info, message: "区域太小，无法生成扇形渐变"))
            return
        }

        let alphaLockTexture = layerTransparentPixelLockEnabled(layerID) ? texture : nil

        guard let commandBuffer = bootstrap.metalContext.commandQueue.makeCommandBuffer() else {
            showStatus(.init(kind: .error, message: "无法创建渐变命令缓冲"))
            return
        }

        guard let resultTexture = makePixelEditTextureCopy(from: texture) else {
            showStatus(.init(kind: .error, message: "无法准备渐变，画布未改变"))
            return
        }
        let renderPassDescriptor = MTLRenderPassDescriptor()
        renderPassDescriptor.colorAttachments[0].texture = resultTexture
        renderPassDescriptor.colorAttachments[0].loadAction = .load
        renderPassDescriptor.colorAttachments[0].storeAction = .store

        guard bootstrap.sectorGradientRenderer.encode(
            into: renderPassDescriptor,
            commandBuffer: commandBuffer,
            canvasSize: workspace.document.canvasSize,
            center: geometry.center,
            pathPoints: geometry.pathPoints,
            maxRadius: geometry.maxRadius,
            color: gradientPreviewColor,
            settings: gradientRenderSettings,
            paintJitterAmount: displayedPaintJitterAmount,
            paintContrastAmount: displayedPaintContrastAmount,
            distortionAmount: workspace.toolSession.brush.jitterAmount,
            maskQuality: .commit,
            selectionShape: workspace.selection.committedShape,
            alphaLockTexture: alphaLockTexture
        ) else {
            showStatus(.init(kind: .error, message: "无法生成渐变，画布未改变"))
            return
        }

        prepareGradientApplication(
            commandBuffer,
            layerID: layerID,
            sourceTexture: texture,
            resultTexture: resultTexture,
            tool: .sectorGradient,
            successMessage: "已应用扇形渐变",
            failureMessage: "无法完成扇形渐变提交",
            geometry: .sector(geometry)
        )
        submitted = isApplyingGradientCommit || isPreparingDocumentEdit
    }
}
