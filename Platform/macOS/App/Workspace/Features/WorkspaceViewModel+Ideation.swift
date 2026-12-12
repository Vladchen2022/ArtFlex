import AppKit
@preconcurrency import Metal

extension WorkspaceViewModel {
    var ideationActiveBranchViewModel: WorkspaceViewModel? {
        ideationSession?.activeBranchViewModel
    }

    func startIdeationSession() {
        guard !isSavingSnapshot, !isPreparingSnapshotCompare else {
            showStatus(.init(kind: .info, message: "快照任务完成后再进入方案试探"))
            return
        }
        guard snapshotCompareSession == nil else {
            showStatus(.init(kind: .info, message: "快照对比期间不可进入方案试探"))
            return
        }
        guard ideationSession == nil else {
            showStatus(.init(kind: .info, message: "方案试探已开启"))
            return
        }
        let branchCopies = saturatingMultiply(
            currentLiveSurfaceByteCount(),
            by: 4
        )
        let branchCompositeBytes = saturatingMultiply(
            saturatingMultiply(
                workspace.document.canvasSize.width,
                by: workspace.document.canvasSize.height
            ),
            by: 4
        )
        guard ensureDocumentResourceBudget(
            additionalWorkingBytes: saturatingAdd(branchCopies, branchCompositeBytes),
            action: "进入方案试探"
        ) else { return }

        do {
            _ = flushBrushEditingBoundary(reason: "startIdeationSession")
            suspendTimelapseForIdeationIfNeeded()
            let sourceWorkspace = bootstrap.workspaceStore.state
            let baseCompositeTexture = try makeVisibleCompositeTexture()
            ideationSession = try IdeationSessionState(
                hostViewModel: self,
                sourceWorkspace: sourceWorkspace,
                sourceLayerSurfaceStore: bootstrap.layerSurfaceStore,
                baseCompositeTexture: baseCompositeTexture,
                metalContext: bootstrap.metalContext,
                sharedMetalServices: bootstrap.sharedMetalServices
            )
            showStatus(.init(kind: .success, message: "已进入方案试探"))
        } catch {
            resumeTimelapseAfterIdeationIfNeeded()
            showStatus(.init(kind: .error, message: error.localizedDescription))
        }
    }

    func cancelIdeationSession() {
        ideationSession = nil
        resumeTimelapseAfterIdeationIfNeeded()
        showStatus(.init(kind: .info, message: "已退出方案试探"))
    }

    func applySelectedIdeationVariantToMainCanvas() {
        guard let ideationSession else { return }

        do {
            _ = ideationSession.activeBranchViewModel.flushBrushEditingBoundary(
                reason: "applySelectedIdeationVariantToMainCanvas.ideationBranch"
            )
            let snapshot = try ideationSession.activeBranchViewModel.makeVisibleCompositeTexture()
            guard let deltaSnapshot = try ideationDeltaSnapshot(
                variantTexture: snapshot,
                baseTexture: ideationSession.baseCompositeTexture
            ) else {
                showStatus(.init(kind: .info, message: "当前方案没有可附加到新图层的可见差异"))
                return
            }
            let slotIndex = ideationSession.selectedBranchIndex + 1
            try appendCompositeSnapshotAsNewLayer(
                deltaSnapshot,
                named: "方案试探 \(slotIndex)"
            )
            self.ideationSession = nil
            resumeTimelapseAfterIdeationIfNeeded(recordCurrentCanvas: true)
            showStatus(.init(kind: .success, message: "已将方案 \(slotIndex) 应用于主画布"))
        } catch {
            showStatus(.init(kind: .error, message: error.localizedDescription))
        }
    }

    func exportIdeationVariantsToDisk() {
        guard ideationSession != nil else { return }
        bootstrap.filePanelService.presentDirectorySelectionPanel(
            title: "选择草图导出文件夹",
            prompt: "导出",
            completion: documentScopedFileSelection { owner, url in
                if let url { owner.exportIdeationVariants(to: url) }
            }
        )
    }

    private func exportIdeationVariants(to directoryURL: URL) {
        guard let ideationSession else { return }
        let defaultDirectoryName = "\(workspace.document.metadata.name)-方案试探"
        let boxedExporter = WorkspaceUncheckedBox(bootstrap.pngExporter)
        let boxedSerializer = WorkspaceUncheckedBox(bootstrap.textureSerializer)

        showStatus(.init(kind: .info, message: "正在导出 4 个草图..."))

        do {
            var composites: [(index: Int, submission: CanvasCompositeSubmission)] = []
            composites.reserveCapacity(ideationSession.branches.count)
            for (index, branch) in ideationSession.branches.enumerated() {
                _ = branch.viewModel.flushBrushEditingBoundary(
                    reason: "exportIdeationVariantsToDisk.branch\(index)"
                )
                composites.append(
                    (
                        index: index,
                        submission: try branch.viewModel.composites.submitComposite(
                            document: branch.viewModel.bootstrap.workspaceStore.state.document, includesLiveBrushContent: false
                        )
                    )
                )
            }
            let submissions = composites

            Task { [weak self] in
                guard let self else { return }
                let result = await Task.detached(priority: .utility) {
                    Result {
                        for entry in submissions {
                            let snapshot = try boxedSerializer.value.snapshot(texture: entry.submission.completedTexture())
                            let outputURL = directoryURL
                                .appendingPathComponent("\(defaultDirectoryName)-\(entry.index + 1).png")
                            try boxedExporter.value.export(snapshot: snapshot, to: outputURL)
                        }
                    }
                }.value

                do {
                    try result.get()
                    self.showStatus(.init(kind: .success, message: "已导出 4 个草图"))
                } catch {
                    self.showStatus(.init(kind: .error, message: error.localizedDescription))
                }
            }
        } catch {
            showStatus(.init(kind: .error, message: error.localizedDescription))
        }
    }

    func showIdeationSyncError(_ error: Error) {
        showStatus(.init(kind: .error, message: "方案同步失败：\(error.localizedDescription)"))
    }

    func applyIdeationOperation(_ operation: IdeationCanvasOperation) {
        let savedActivityHandler = ideationBranchActivityHandler
        ideationBranchActivityHandler = nil
        isApplyingMirroredIdeationOperation = true
        defer {
            isApplyingMirroredIdeationOperation = false
            ideationBranchActivityHandler = savedActivityHandler
        }

        switch operation {
        case .beginStroke(let paintVariationSeed):
            beginStrokeIfNeeded(paintVariationSeed: paintVariationSeed)
        case .applyStroke(let samples):
            applyStroke(samples: samples)
        case .endStroke:
            endStroke()
            refreshLightweight(reason: "applyIdeationOperation.endStroke")
        case .beginGradientDrag(let point, let modifiers):
            beginGradientDrag(at: point, modifiers: modifiers.eventFlags)
        case .updateGradientDrag(let point, let modifiers):
            updateGradientDrag(to: point, modifiers: modifiers.eventFlags)
        case .endGradientDrag(let point, let modifiers):
            endGradientDrag(at: point, modifiers: modifiers.eventFlags)
        case .enterGradientEditing:
            enterGradientEditingViaShift()
        case .applyGradientSession:
            applyActiveGradientSession()
        case .cancelGradientSession:
            cancelCanvasToolInteraction()
        case .beginStraightLineDrag(
            let point,
            let brushSize,
            let paintVariationSeed,
            let thicknessAdjustmentDeadZone
        ):
            beginStraightLineDrag(
                at: point,
                paintVariationSeed: paintVariationSeed,
                initialBrushSize: brushSize,
                thicknessAdjustmentDeadZone: thicknessAdjustmentDeadZone
            )
        case .updateStraightLineDrag(let points):
            updateStraightLineDrag(along: points)
        case .endStraightLineDrag(let point):
            endStraightLineDrag(at: point)
        case .commitStraightLine:
            _ = commitPendingStraightLine()
        case .cancelStraightLine:
            cancelStraightLineInteraction()
        case .fillAtPoint(let point):
            fillAtPoint(point)
        case .applyCanvasCrop(let bounds):
            canvasCropState.bounds = bounds
            applyCanvasCrop()
        case .handleCanvasToolClick(let point, let modifiers, let clickCount, let paintVariationSeed):
            handleCanvasToolClick(
                at: point,
                modifiers: modifiers.eventFlags,
                clickCount: clickCount,
                paintVariationSeed: paintVariationSeed
            )
        case .beginSelection(let kind, let start, let modifiers):
            beginSelection(kind: kind, at: start, modifiers: modifiers.eventFlags)
        case .updateSelection(let point, let modifiers):
            updateSelection(to: point, modifiers: modifiers.eventFlags)
        case .commitSelection(let end, let modifiers):
            commitSelection(at: end, modifiers: modifiers.eventFlags)
        case .moveSelectionPreview(let deltaX, let deltaY):
            moveSelectionPreview(by: deltaX, deltaY: deltaY)
        case .commitSelectionMove:
            commitSelectionMove()
        case .setFreeTransformToolMode(let mode):
            setFreeTransformToolMode(mode)
        case .beginSelectionTransform(let start, let mode, let modifiers):
            beginSelectionTransform(at: start, mode: mode, modifiers: modifiers.eventFlags)
        case .updateSelectionTransform(let point):
            updateSelectionTransform(to: point)
        case .commitSelectionTransform(let end):
            commitSelectionTransform(at: end)
        case .setTransformPreviewOffset(let offset):
            setTransformPreviewOffset(offset)
        case .applySelectionTransform:
            applySelectionTransform()
        case .cancelSelectionTransform:
            cancelSelectionTransform()
        }
    }

    func makeIdeationEditingContext() -> IdeationEditingContext {
        IdeationEditingContext(
            toolSession: workspace.toolSession,
            colorPanel: workspace.colorPanel,
            brushLibrary: workspace.brushLibrary,
            patternLibrary: workspace.patternLibrary,
            textureFillLibrary: workspace.textureFillLibrary,
            tipImageLibrary: workspace.tipImageLibrary,
            generator: workspace.generator
        )
    }

    func applyIdeationEditingContext(_ context: IdeationEditingContext) {
        let current = workspace
        var didChange = false
        if current.toolSession != context.toolSession {
            bootstrap.workspaceStore.updateToolSession { $0 = context.toolSession }
            didChange = true
        }
        if current.colorPanel != context.colorPanel {
            bootstrap.workspaceStore.updateColorPanel { $0 = context.colorPanel }
            didChange = true
        }
        if current.brushLibrary != context.brushLibrary {
            bootstrap.workspaceStore.updateBrushLibrary { $0 = context.brushLibrary }
            didChange = true
        }
        if current.patternLibrary != context.patternLibrary {
            bootstrap.workspaceStore.updatePatternLibrary { $0 = context.patternLibrary }
            didChange = true
        }
        if current.textureFillLibrary != context.textureFillLibrary {
            bootstrap.workspaceStore.updateTextureFillLibrary { $0 = context.textureFillLibrary }
            didChange = true
        }
        if current.tipImageLibrary != context.tipImageLibrary {
            bootstrap.workspaceStore.updateTipImageLibrary { $0 = context.tipImageLibrary }
            didChange = true
        }
        if current.generator != context.generator {
            bootstrap.workspaceStore.updateGenerator { $0 = context.generator }
            didChange = true
        }
        guard didChange else { return }
        refreshLightweight()
    }

    func relayIdeationOperation(_ operation: IdeationCanvasOperation) {
        guard !isApplyingMirroredIdeationOperation else { return }
        ideationOperationHandler?(operation)
    }

    func suspendTimelapseForIdeationIfNeeded() {
        shouldResumeTimelapseAfterIdeation = timelapseRecorder.isRecording
        guard shouldResumeTimelapseAfterIdeation else { return }
        timelapseRecorder.stopRecording()
    }

    func resumeTimelapseAfterIdeationIfNeeded(recordCurrentCanvas: Bool = false) {
        guard shouldResumeTimelapseAfterIdeation else { return }
        shouldResumeTimelapseAfterIdeation = false

        syncTimelapseDocumentContext()
        do {
            _ = try timelapseRecorder.startRecording(
                documentName: workspace.document.metadata.name,
                documentFileURL: currentProjectURL
            )
            if recordCurrentCanvas {
                timelapseRecorder.noteCanvasChanged(
                    revision: documentChangeRevision,
                    documentName: workspace.document.metadata.name,
                    documentFileURL: currentProjectURL
                )
            }
        } catch {
            showStatus(.init(kind: .error, message: "恢复录像失败：\(error.localizedDescription)"))
        }
    }

    func cloneWorkspaceForIdeation(
        from sourceWorkspace: WorkspaceState,
        sourceLayerSurfaceStore: StageOneLayerSurfaceStore
    ) throws {
        let prepared = try LayerSurfaceTransfer.share(
            document: sourceWorkspace.document, source: sourceLayerSurfaceStore
        )
        bootstrap.workspaceStore.replaceState(sourceWorkspace)
        bootstrap.layerSurfaceStore.adoptContents(of: prepared)
        bootstrap.historyController.resetHistory()
        refresh()
    }

    func appendCompositeSnapshotAsNewLayer(
        _ snapshot: LayerTextureSnapshot,
        named layerName: String,
        fitWithinCanvas: Bool = false
    ) throws {
        let canvas = workspace.document.canvasSize
        let needsDownscale = fitWithinCanvas && (snapshot.width > canvas.width || snapshot.height > canvas.height)
        guard ensureDocumentResourceBudget(
            additionalPaintLayers: 1,
            additionalWorkingBytes: needsDownscale ? snapshot.pixelData.count : 0,
            action: "将结果加入新图层"
        ) else {
            throw CocoaError(.fileWriteOutOfSpace)
        }
        let prepared = try prepareLayerDocument()
        let createdLayerID = try prepared.addLayer(named: layerName)
        let texture = try prepared.writableTexture(for: createdLayerID)
        if needsDownscale {
            try prepared.restoreFittedSnapshot(snapshot, into: texture, serializer: bootstrap.textureSerializer,
                                               presenter: bootstrap.canvasPresenter)
        } else {
            let x = fitWithinCanvas ? (canvas.width - snapshot.width) / 2 : 0
            let y = fitWithinCanvas ? (canvas.height - snapshot.height) / 2 : 0
            try bootstrap.textureSerializer.restore(snapshot: snapshot, into: texture, destinationX: x, destinationY: y)
        }
        guard checkpointHistoryIfPossible(operationKind: "layer.appendCompositeSnapshot", topologyOperation: true,
            captureMode: .topologyDelta(changedLayerIDs: [])) else { throw CocoaError(.fileWriteUnknown) }
        publishLayerDocument(prepared)
        refresh(invalidatedLayerIDs: [createdLayerID])
        noteCanvasContentChanged(changedLayerIDs: [createdLayerID])
    }

    private func ideationDeltaSnapshot(
        variantTexture: MTLTexture,
        baseTexture: MTLTexture
    ) throws -> LayerTextureSnapshot? {
        guard
            variantTexture.width == baseTexture.width,
            variantTexture.height == baseTexture.height,
            variantTexture.pixelFormat == baseTexture.pixelFormat
        else {
            throw CocoaError(.fileReadCorruptFile)
        }

        guard let deltaTexture = bootstrap.layerSurfaceStore.makeTexture(
            width: variantTexture.width,
            height: variantTexture.height,
            pixelFormat: variantTexture.pixelFormat,
            metal: bootstrap.metalContext
        ) else {
            throw CocoaError(.fileWriteUnknown)
        }

        let renderPassDescriptor = MTLRenderPassDescriptor()
        renderPassDescriptor.colorAttachments[0].texture = deltaTexture
        renderPassDescriptor.colorAttachments[0].loadAction = .clear
        renderPassDescriptor.colorAttachments[0].storeAction = .store
        renderPassDescriptor.colorAttachments[0].clearColor = MTLClearColor(
            red: 0,
            green: 0,
            blue: 0,
            alpha: 0
        )
        guard let commandBuffer = bootstrap.metalContext.commandQueue.makeCommandBuffer() else {
            throw CocoaError(.fileWriteUnknown)
        }
        bootstrap.visibleDeltaRenderer.encode(
            variantTexture: variantTexture,
            baseTexture: baseTexture,
            into: renderPassDescriptor,
            commandBuffer: commandBuffer
        )
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()

        let snapshot = try bootstrap.textureSerializer.snapshot(texture: deltaTexture)
        let hasVisibleDelta = snapshot.pixelData.withUnsafeBytes { rawBuffer in
            let bytes = rawBuffer.bindMemory(to: UInt8.self)
            return stride(from: 3, to: bytes.count, by: 4).contains { bytes[$0] > 0 }
        }
        return hasVisibleDelta ? snapshot : nil
    }
}
