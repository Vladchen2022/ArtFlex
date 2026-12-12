import AppKit
import os
@preconcurrency import Metal

extension WorkspaceViewModel {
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
            guard editingSessions.maskStroke == nil, flushBrushEditingBoundary(reason: "mask.begin") else { return }
            do {
                editingSessions.maskStroke = try bootstrap.layerSurfaceStore.prepareMaskStroke(for: layerID)
            } catch {
                showStatus(.init(kind: .error, message: error.localizedDescription))
            }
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
            guard flushBrushEditingBoundary(reason: "brush.bake") else { return }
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
            guard let edit = editingSessions.maskStroke else { return }
            editingSessions.maskStroke = nil
            strokePacketCount = 0
            do {
                let applied = try bootstrap.layerSurfaceStore.commitMask(edit) { region in
                    checkpointHistoryIfPossible(operationKind: "layerMask.stroke", candidateChangedLayerIDs: [layerID],
                        captureMode: .inPlaceChangedLayers([layerID]), pixelRegion: region)
                }
                guard applied else { discardMaskStroke(edit); return }
            } catch {
                discardMaskStroke(edit)
                showStatus(.init(kind: .error, message: error.localizedDescription))
                return
            }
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
        guard let edit = editingSessions.maskStroke, edit.layerID == layerID else { return true }
        var continuousSamples = samples
        if let previous = edit.lastSample, continuousSamples.first != previous {
            continuousSamples.insert(previous, at: 0)
        }
        do {
            let bounds = try bootstrap.layerMaskStrokeRenderer.render(samples: continuousSamples,
                brush: workspace.toolSession.brush, targetValue: resolvedLayerMaskStrokeTargetValue(),
                into: edit.texture, commandQueue: bootstrap.metalContext.commandQueue, submitted: edit.track)
            edit.lastSample = samples.last
            if let bounds {
                edit.include(bounds)
                canvasContentRevision &+= 1
                refreshCanvasContentOnly()
            }
        } catch {
            discardMaskStroke(edit)
            showStatus(.init(kind: .error, message: error.localizedDescription))
        }
        return true
    }

    private func discardMaskStroke(_ edit: StageOneLayerSurfaceStore.MaskStroke) {
        editingSessions.maskStroke = nil
        bootstrap.layerSurfaceStore.dismissMaskPreview(edit)
        if edit.region != nil {
            canvasContentRevision &+= 1
            refreshCanvasContentOnly()
        }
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
        bootstrap.strokeEngine.hasOpenStroke || bootstrap.strokeEngine.hasPendingBrushWork || bootstrap.strokeEngine.hasPendingBrushCommitJobs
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
        do {
            let brush = workspace.toolSession.activeTool == .brush
            if try brushCommits.publishReady(hadLiveWork: hadLiveBrushWorkThisFrame, keepAdjustable: brush) {
                if brush && bootstrap.strokeEngine.hasPendingBrushCommitJobs {
                    syncRecentBrushAdjustmentState()
                } else {
                    clearRecentBrushAdjustmentState()
                }
            }
        } catch {
            showStatus(.init(kind: .error, message: error.localizedDescription))
        }
    }

    /// Success includes an idle editor. A caller must stop on failure.
    func flushBrushEditingBoundary(reason: String) -> Bool {
        do {
            try requireCommittedBrush(reason: reason)
            return true
        } catch {
            showStatus(.init(kind: .error, message: error.localizedDescription))
            return false
        }
    }

    func requireCommittedBrush(reason: String) throws {
        guard editingSessions.maskStroke == nil else { throw CanvasResourceError(message: "请先完成蒙版笔触") }
        let linePending = straightLineState.phase == .pending
        if linePending && !commitPendingStraightLine() {
            throw CanvasResourceError(message: "直线尚未提交，已保留预览，请重试")
        }
        let changed = try brushCommits.finish(reason: reason)
        if changed || recentBrushAdjustmentSelectedCount != 0 || isRecentBrushSelectionHighlightActive {
            clearRecentBrushAdjustmentState()
        }
        if changed || linePending { invalidateWholeLayerInteractionBoundsCache() }
    }

    func isBrushLikeTool(_ tool: ToolKind) -> Bool {
        tool == .brush || tool == .eraser || tool == .smudge
    }

    func invalidateWholeLayerInteractionBoundsCache() {
        interactionBounds.reset()
        lastLoggedWholeLayerOverlayUsesInteractionBounds = nil
    }
}
