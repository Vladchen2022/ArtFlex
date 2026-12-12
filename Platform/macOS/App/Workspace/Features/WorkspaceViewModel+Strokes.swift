import AppKit
import os
@preconcurrency import Metal

extension WorkspaceViewModel {
    var maskStrokeHistoryAccepted: Bool {
        get { editingSessions.maskStrokeHistoryAccepted }
        set { editingSessions.maskStrokeHistoryAccepted = newValue }
    }

    var lastLayerMaskStrokeSample: CanvasStrokeSample? {
        get { editingSessions.lastLayerMaskStrokeSample }
        set { editingSessions.lastLayerMaskStrokeSample = newValue }
    }

    func applyStroke(samples: [CanvasStrokeSample]) {
        guard paintingBlocker == nil, selectionRefinementDraft == nil, textureAdjustmentSettings == nil else { return }
        if !samples.isEmpty, isHistoryNavigating || historyNavigator.isPreviewing { historyNavigator.abandonHistoryPreviewForEditing() }
        if !samples.isEmpty, rasterJobs.kind == .generator { rasterJobs.cancel() }
        if applyLayerMaskStrokeIfNeeded(samples: samples) {
            return
        }
        if workspace.toolSession.activeTool == .colorVitalization {
            applyColorAdjustmentStroke(samples: samples)
            return
        }
        if workspace.toolSession.activeTool == .brightnessAdjust {
            switch brightnessAdjustmentEditorMode {
            case .colorParameters:
                applyColorAdjustmentStroke(samples: samples)
            case .curves:
                applyCurveAdjustmentStroke(samples: samples)
            }
            return
        }
        dispatchCanvasStrokeSamples(
            samples,
            relayOriginalSamples: samples,
            recordsPaintingActivity: true
        )
    }

    private func dispatchCanvasStrokeSamples(
        _ samples: [CanvasStrokeSample],
        relayOriginalSamples: [CanvasStrokeSample]?,
        recordsPaintingActivity: Bool
    ) {
        guard !samples.isEmpty else { return }
        let diagnosticsEnabled = RuntimeDiagnostics.brushHotPathLoggingEnabled
        let applyStartNs = diagnosticsEnabled ? DispatchTime.now().uptimeNanoseconds : 0
        if relayOriginalSamples != nil {
            ideationBranchActivityHandler?()
        }
        let packetIndex = strokePacketCount
        let skipLeadingStamp = packetIndex > 0
        _ = resolvedToolSessionForCanvasStrokes()
        if activePaintVariationSeed == 0 {
            activePaintVariationSeed = makePaintVariationSeed()
        }
        guard let strokePayload = bootstrap.interactionController.makeStrokeDescriptor(
            samples: samples,
            skipLeadingStamp: skipLeadingStamp,
            paintVariationSeed: activePaintVariationSeed
        ) else {
            if diagnosticsEnabled {
                let applyDurationMs = Double(DispatchTime.now().uptimeNanoseconds - applyStartNs) / 1_000_000
                brushStrokeLogger.debug("[brush-feel] applyStrokeMainThreadMs=\(applyDurationMs, privacy: .public)")
            }
            return
        }

        if isGeneratorStrokeModeEnabled, strokePayload.stroke.tool == .brush {
            generatorStrokeSession.apply(strokePayload.stroke, settings: workspace.generator) { stroke in
                _ = bootstrap.strokeEngine.applyStroke(stroke, to: strokePayload.layerID)
            }
            if recordsPaintingActivity, !isApplyingMirroredIdeationOperation {
                drawingStatsController.recordPaintingActivity()
            }
            strokePacketCount += 1
            if diagnosticsEnabled {
                let applyDurationMs = Double(DispatchTime.now().uptimeNanoseconds - applyStartNs) / 1_000_000
                brushStrokeLogger.debug("[brush-feel] applyStrokeMainThreadMs=\(applyDurationMs, privacy: .public)")
            }
            return
        }

        let livePathMetric = bootstrap.strokeEngine.applyStroke(
            strokePayload.stroke,
            to: strokePayload.layerID
        )
        if diagnosticsEnabled {
            brushStrokeLogger.debug(
                "[packet] index=\(packetIndex, privacy: .public) skipLeadingStamp=\(skipLeadingStamp, privacy: .public) incomingPoints=\(samples.count, privacy: .public) livePathMetric=\(livePathMetric, privacy: .public)"
            )
            let applyDurationMs = Double(DispatchTime.now().uptimeNanoseconds - applyStartNs) / 1_000_000
            brushStrokeLogger.debug("[brush-feel] applyStrokeMainThreadMs=\(applyDurationMs, privacy: .public)")
        }
        if recordsPaintingActivity, !isApplyingMirroredIdeationOperation {
            drawingStatsController.recordPaintingActivity()
        }
        strokePacketCount += 1
        if let relayOriginalSamples {
            relayIdeationOperation(.applyStroke(relayOriginalSamples))
        }
    }

    func beginStrokeIfNeeded(paintVariationSeed seedOverride: UInt32? = nil) {
        guard selectionRefinementDraft == nil, textureAdjustmentSettings == nil else { return }
        guard checkPaintingTarget() else { return }
        discardRecentTextureFill()
        let auditEnabled = PerformanceAuditStore.shared.isRecordingEnabled
        let startNs = auditEnabled ? DispatchTime.now().uptimeNanoseconds : 0
        defer {
            if auditEnabled {
                let ms = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000
                PerformanceAuditStore.shared.recordDuration("WorkspaceViewModel.beginStrokeIfNeeded", ms: ms)
            }
        }
        ideationBranchActivityHandler?()
        strokePacketCount = 0

        if let layerID = activeMaskEditingLayerID,
           layerID == workspace.document.activeLayerID,
           workspace.document.layer(layerID)?.mask != nil,
           workspace.toolSession.activeTool == .brush || workspace.toolSession.activeTool == .eraser {
            lastLayerMaskStrokeSample = nil
            maskStrokeHistoryAccepted = false
            maskStrokeHistoryAccepted = checkpointHistoryIfPossible(
                operationKind: "layerMask.stroke",
                candidateChangedLayerIDs: [layerID],
                captureMode: .inPlaceChangedLayers([layerID])
            )
            return
        }

        if workspace.toolSession.activeTool == .colorVitalization {
            beginColorAdjustmentStrokeIfNeeded()
            return
        }
        if workspace.toolSession.activeTool == .brightnessAdjust {
            switch brightnessAdjustmentEditorMode {
            case .colorParameters:
                beginColorAdjustmentStrokeIfNeeded()
            case .curves:
                beginCurveAdjustmentStrokeIfNeeded()
            }
            return
        }

        let activeLayerID = workspace.document.activeLayerID
        if let activeLayer = workspace.document.layer(activeLayerID),
           activeLayer.isPaintLayer,
           !workspace.document.isLayerEffectivelyVisible(activeLayerID) {
            showStatus(.init(kind: .info, message: "当前图层不可见，请先显示图层再绘画"))
            return
        }

        guard let layerID = bootstrap.interactionController.activeEditableLayerID() else {
            return
        }

        if shouldBakeRecentBrushAdjustmentBeforeStartingNewBrushStroke() {
            _ = drainPendingBrushCommitsIfNeeded(resetLiveSession: true)
        }
        if isGeneratorStrokeModeEnabled,
           workspace.toolSession.activeTool == .brush,
           !GeneratorFeatureSupport.support(for: workspace.generator.kind).supports(.directStroke) {
            showStatus(.init(kind: .info, message: "\(workspace.generator.kind.displayName) 仅支持区域生成"))
            return
        }

        if !isBrushLikeTool(workspace.toolSession.activeTool) {
            checkpointHistoryIfPossible()
        }

        let paintVariationSeed = seedOverride ?? makePaintVariationSeed()
        activePaintVariationSeed = paintVariationSeed
        bootstrap.strokeEngine.beginStrokeIfNeeded(
            toolSession: resolvedToolSessionForCanvasStrokes(),
            layerID: layerID
        )
        relayIdeationOperation(.beginStroke(paintVariationSeed: paintVariationSeed))
    }

    func endStroke() {
        if let layerID = activeMaskEditingLayerID,
           layerID == workspace.document.activeLayerID,
           workspace.document.layer(layerID)?.mask != nil,
           workspace.toolSession.activeTool == .brush || workspace.toolSession.activeTool == .eraser {
            guard maskStrokeHistoryAccepted else { return }
            maskStrokeHistoryAccepted = false
            lastLayerMaskStrokeSample = nil
            maskStrokeHistoryAccepted = false
            strokePacketCount = 0
            noteCanvasContentChanged(changedLayerIDs: [layerID])
            refresh(invalidatedLayerIDs: [layerID])
            return
        }
        if workspace.toolSession.activeTool == .colorVitalization {
            endColorAdjustmentStroke()
            return
        }
        if workspace.toolSession.activeTool == .brightnessAdjust {
            switch brightnessAdjustmentEditorMode {
            case .colorParameters:
                endColorAdjustmentStroke()
            case .curves:
                endCurveAdjustmentStroke()
            }
            return
        }
        ideationBranchActivityHandler?()
        bootstrap.strokeEngine.endStroke()
        strokePacketCount = 0
        activePaintVariationSeed = 0
        generatorStrokeSession = .init(kind: workspace.generator.kind)
        noteCanvasContentChanged(changedLayerIDs: [workspace.document.activeLayerID])
        relayIdeationOperation(.endStroke)
    }

    private func applyLayerMaskStrokeIfNeeded(samples: [CanvasStrokeSample]) -> Bool {
        guard let layerID = activeMaskEditingLayerID,
              layerID == workspace.document.activeLayerID,
              workspace.document.layer(layerID)?.mask != nil,
              workspace.toolSession.activeTool == .brush || workspace.toolSession.activeTool == .eraser,
              !samples.isEmpty else {
            return false
        }
        guard maskStrokeHistoryAccepted else { return true }
        var continuousSamples = samples
        if let lastLayerMaskStrokeSample,
           continuousSamples.first != lastLayerMaskStrokeSample {
            continuousSamples.insert(lastLayerMaskStrokeSample, at: 0)
        }
        bootstrap.layerSurfaceStore.editMask(for: layerID) { texture in
            bootstrap.layerMaskStrokeRenderer.render(samples: continuousSamples, brush: workspace.toolSession.brush,
                targetValue: resolvedLayerMaskStrokeTargetValue(), into: texture, commandQueue: bootstrap.metalContext.commandQueue)
        }
        lastLayerMaskStrokeSample = samples.last
        canvasContentRevision &+= 1
        refreshCanvasContentOnly()
        return true
    }

    private func resolvedLayerMaskStrokeTargetValue() -> Float {
        guard workspace.toolSession.activeTool == .brush else { return 0 }
        let color = workspace.toolSession.selectedColor
        // 图层蒙版遵循绘图软件通用的灰度语义：白色显示、黑色隐藏，
        // 中间灰度按感知亮度产生部分显示。橡皮擦始终写入黑色。
        return min(max(
            (color.red * 0.2126) + (color.green * 0.7152) + (color.blue * 0.0722),
            0
        ), 1)
    }

    func makePaintVariationSeed() -> UInt32 {
        UInt32.random(in: 1...UInt32.max)
    }

    func flushPendingBrushWork(into commandBuffer: MTLCommandBuffer) -> BrushFlushMetrics? {
        bootstrap.strokeEngine.flushPendingStrokePackets(into: commandBuffer)
    }

    var hasPendingBrushWork: Bool {
        bootstrap.strokeEngine.hasPendingBrushWork
    }

    /// Recent adjustable strokes are intentionally retained outside HistoryController.
    /// Undo must remain reachable so its existing editing boundary can commit them first.
    var hasPendingBrushEdits: Bool {
        bootstrap.strokeEngine.hasPendingBrushWork || bootstrap.strokeEngine.hasPendingBrushCommitJobs
    }

    func canOpportunisticallyDrainBrushCommits(
        hadLiveBrushWorkThisFrame: Bool
    ) -> Bool {
        let retainedRecentBrushCommitJobs = workspace.toolSession.activeTool == .brush
            ? bootstrap.strokeEngine.recentAdjustableBrushCommitLimit
            : 0
        return bootstrap.strokeEngine.canOpportunisticallyDrainPendingBrushCommitJobs(
            hadLiveBrushWorkThisFrame: hadLiveBrushWorkThisFrame,
            retainedRecentBrushCommitJobs: retainedRecentBrushCommitJobs
        )
    }

    func brushDisplayTexture(for layerID: LayerID) -> MTLTexture? {
        if let liveTexture = activeCurveAdjustmentPreviewTexture(for: layerID) {
            return liveTexture
        }
        if let liveTexture = activeColorAdjustmentPreviewTexture(for: layerID) {
            return liveTexture
        }
        return bootstrap.strokeEngine.displayTexture(for: layerID)
    }

    func opportunisticallyDrainBrushCommits(hadLiveBrushWorkThisFrame: Bool) {
        bootstrap.strokeEngine.onInteractiveCommitReady = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.opportunisticallyDrainBrushCommits(hadLiveBrushWorkThisFrame: false)
                self.refreshCanvasContentOnly()
            }
        }
        bootstrap.strokeEngine.prepareInteractiveCheckpoint = { [weak self] job in
            guard let self else { throw CancellationError() }
            guard let bounds = job.renderedPixelBounds, !bounds.isEmpty else {
                return BrushCommitCheckpointPreparation(isReady: { true }, commit: { [weak self] in
                    guard let self else { throw CancellationError() }
                    try self.captureBrushCommitCheckpoint(for: job)
                    self.hasUnsavedChanges = true
                })
            }
            let ticket = try self.bootstrap.historyController.enqueueSnapshots(for: job.layerID,
                region: .init(originX: bounds.originX, originY: bounds.originY, width: bounds.width, height: bounds.height))
            if let ready = self.bootstrap.strokeEngine.onInteractiveCommitReady { ticket.notifyWhenReady(ready) }
            return BrushCommitCheckpointPreparation(isReady: { ticket.isReady }, commit: { [weak self] in
                guard let self else { throw CancellationError() }
                try self.captureBrushCommitCheckpoint(for: job, preparedSnapshots: ticket.read())
                self.hasUnsavedChanges = true
            })
        }
        let auditEnabled = PerformanceAuditStore.shared.isRecordingEnabled
        let startNs = auditEnabled ? DispatchTime.now().uptimeNanoseconds : 0
        defer {
            if auditEnabled {
                let ms = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000
                PerformanceAuditStore.shared.recordDuration("WorkspaceViewModel.opportunisticallyDrainBrushCommits", ms: ms)
            }
        }
        guard bootstrap.strokeEngine.hasPendingBrushCommitJobs else {
            return
        }

        do {
            let result = try bootstrap.strokeEngine.opportunisticDrainPendingBrushCommitJobs(
                hadLiveBrushWorkThisFrame: hadLiveBrushWorkThisFrame,
                maxJobs: 1,
                maxCpuMs: 0.75,
                retainedRecentBrushCommitJobs: workspace.toolSession.activeTool == .brush
                    ? bootstrap.strokeEngine.recentAdjustableBrushCommitLimit
                    : 0
            ) { [self] job in
                try captureBrushCommitCheckpoint(for: job)
                hasUnsavedChanges = true
            }

            if result.drainedJobs > 0 {
                canUndo = bootstrap.historyController.canUndo
                canRedo = bootstrap.historyController.canRedo
                if workspace.toolSession.activeTool != .brush || !bootstrap.strokeEngine.hasPendingBrushCommitJobs {
                    clearRecentBrushAdjustmentState()
                } else {
                    syncRecentBrushAdjustmentState()
                }
            }
        } catch {
            showStatus(.init(kind: .error, message: error.localizedDescription))
        }
    }

    @discardableResult
    func flushBrushEditingBoundary(reason: String) -> Bool {
        _ = reason
        let hadPendingStraightLine = straightLineState.phase == .pending
        let didCommitStraightLine = hadPendingStraightLine && commitPendingStraightLine()
        let hadPendingWork = flushPendingBrushWorkAtEditingBoundaryIfNeeded()
        let hadPendingCommits = drainPendingBrushCommitsIfNeeded(resetLiveSession: true)
        if didCommitStraightLine || hadPendingWork || hadPendingCommits {
            invalidateWholeLayerInteractionBoundsCache()
        }
        return didCommitStraightLine || hadPendingWork || hadPendingCommits
    }

    @discardableResult
    private func flushPendingBrushWorkAtEditingBoundaryIfNeeded() -> Bool {
        guard bootstrap.strokeEngine.hasPendingBrushWork else {
            return false
        }
        guard let commandBuffer = bootstrap.metalContext.commandQueue.makeCommandBuffer() else {
            showStatus(.init(kind: .error, message: "无法刷新待提交的笔刷内容"))
            return false
        }

        let didFlushLiveWork = flushPendingBrushWork(into: commandBuffer) != nil
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        return didFlushLiveWork
    }

    func drainPendingBrushCommitsIfNeeded(resetLiveSession: Bool) -> Bool {
        // Mouse-up queues live events; the next display frame may not have encoded them yet.
        // Resetting that live session after draining only commitQueue would discard the stroke.
        _ = flushPendingBrushWorkAtEditingBoundaryIfNeeded()
        guard !bootstrap.strokeEngine.hasPendingBrushWork else { return false }
        let hadPendingCommits = bootstrap.strokeEngine.hasPendingBrushCommitJobs

        if hadPendingCommits {
            do {
                try bootstrap.strokeEngine.drainPendingBrushCommitJobs { [self] job in
                    try captureBrushCommitCheckpoint(for: job)
                    hasUnsavedChanges = true
                }
                canUndo = bootstrap.historyController.canUndo
                canRedo = bootstrap.historyController.canRedo
                refresh()
            } catch {
                showStatus(.init(kind: .error, message: error.localizedDescription))
                return false
            }
        }

        if resetLiveSession {
            bootstrap.strokeEngine.resetBrushPipelineState()
        }

        if hadPendingCommits || resetLiveSession {
            clearRecentBrushAdjustmentState()
        }

        return hadPendingCommits
    }

    func finishBrushWorkBeforeHistoryNavigation() -> Bool {
        _ = drainPendingBrushCommitsIfNeeded(resetLiveSession: true)
        guard !bootstrap.strokeEngine.hasPendingBrushWork,
              !bootstrap.strokeEngine.hasPendingBrushCommitJobs else {
            showStatus(.init(kind: .error, message: "笔触尚未成功提交，已保留输入并取消历史跳转，请稍后重试"))
            return false
        }
        return true
    }

    func isBrushLikeTool(_ tool: ToolKind) -> Bool {
        tool == .brush || tool == .eraser || tool == .smudge
    }

    func invalidateWholeLayerInteractionBoundsCache() {
        interactionBounds.reset()
        lastLoggedWholeLayerOverlayUsesInteractionBounds = nil
    }

    private func captureBrushCommitCheckpoint(for job: BrushCommitJob,
                                              preparedSnapshots: [LayerHistorySnapshot]? = nil) throws {
        let operationKind: String
        let captureMode: HistoryCaptureMode
        switch job.packets.last?.tool {
        case .brush:
            operationKind = "brush.commit"
            captureMode = .inPlaceChangedLayers([job.layerID])
        case .eraser:
            operationKind = "eraser.commit"
            captureMode = .inPlaceChangedLayers([job.layerID])
        case .smudge:
            operationKind = "smudge.commit"
            captureMode = .inPlaceChangedLayers([job.layerID])
        default:
            operationKind = "brushLike.commit"
            captureMode = .full
        }
        let auditContext = HistoryEligibilityAuditContext(
            operationKind: operationKind,
            candidateChangedLayerIDs: [job.layerID],
            candidateChangedLayerIDsKnown: true,
            comparisonWorkspace: captureHistoryEligibilityComparisonWorkspace()
        )
        if let dirtySnapshots = try preparedSnapshots ?? makeBrushCommitHistorySnapshots(for: job) {
            try bootstrap.historyController.captureCheckpoint(
                captureMode: captureMode,
                providedLayerSnapshots: dirtySnapshots,
                auditContext: auditContext
            )
        } else {
            try bootstrap.historyController.captureCheckpoint(
                captureMode: captureMode,
                auditContext: auditContext
            )
        }
    }

    private func makeBrushCommitHistorySnapshots(
        for job: BrushCommitJob
    ) throws -> [LayerHistorySnapshot]? {
        guard
            job.packets.last.map({ isBrushLikeTool($0.tool) }) == true,
            let bounds = job.renderedPixelBounds,
            !bounds.isEmpty,
            let surfaceID = bootstrap.layerSurfaceStore.surfaceID(for: job.layerID),
            let texture = bootstrap.layerSurfaceStore.readTexture(for: surfaceID),
            bounds.originX >= 0,
            bounds.originY >= 0,
            bounds.originX + bounds.width <= texture.width,
            bounds.originY + bounds.height <= texture.height
        else {
            return nil
        }

        return try bootstrap.historyController.snapshots(for: job.layerID,
            region: .init(originX: bounds.originX, originY: bounds.originY, width: bounds.width, height: bounds.height))
    }
}
