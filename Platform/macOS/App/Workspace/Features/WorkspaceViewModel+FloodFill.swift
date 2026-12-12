import AppKit
@preconcurrency import Metal

extension WorkspaceViewModel {
    private var bucketFillCancellation: WorkCancellation? {
        get { editingSessions.bucketFillCancellation }
        set { editingSessions.bucketFillCancellation = newValue }
    }

    private var bucketFillTask: Task<Void, Never>? {
        get { editingSessions.bucketFillTask }
        set { editingSessions.bucketFillTask = newValue }
    }

    private var bucketFillRequestID: UInt64 {
        get { editingSessions.bucketFillRequestID }
        set { editingSessions.bucketFillRequestID = newValue }
    }

    private(set) var isBucketFillInProgress: Bool {
        get { editingSessions.isBucketFillInProgress }
        set { editingSessions.isBucketFillInProgress = newValue }
    }

    func setFillTolerance(_ tolerance: Float) {
        fillSettings.tolerance = tolerance.isFinite ? min(max(tolerance, 0), 1) : 0
    }

    func setFillContiguous(_ isContiguous: Bool) {
        fillSettings.isContiguous = isContiguous
    }

    func setFillSampleSource(_ source: FillSampleSource) {
        fillSettings.sampleSource = source
    }

    func setFillCloseGapPixels(_ value: Int) {
        fillSettings.closeGapPixels = min(max(value, 0), 16)
    }

    func setFillExpandPixels(_ value: Int) {
        fillSettings.expandPixels = min(max(value, 0), 8)
    }

    func resetFillSettings() {
        fillSettings = .stageOneDefault
    }

    func setSmartSelectionTolerance(_ tolerance: Int) {
        mutateSmartSelectionSettings { $0.tolerance = min(max(tolerance, 0), 255) }
    }

    func setSmartSelectionSampleSize(_ sampleSize: MagicWandSampleSize) {
        mutateSmartSelectionSettings { $0.sampleSize = sampleSize }
    }

    func setSmartSelectionAntiAliased(_ isEnabled: Bool) {
        mutateSmartSelectionSettings { $0.isAntiAliased = isEnabled }
    }

    func setSmartSelectionContiguous(_ isEnabled: Bool) {
        mutateSmartSelectionSettings { $0.isContiguous = isEnabled }
    }

    func setSmartSelectionSampleSource(_ source: MagicWandSampleSource) {
        mutateSmartSelectionSettings { $0.sampleSource = source }
    }

    func setSmartSelectionMode(_ mode: MagicWandSelectionMode) {
        mutateSmartSelectionSettings { $0.selectionMode = mode }
    }

    private func mutateSmartSelectionSettings(_ mutation: (inout SmartSelectionSettings) -> Void) {
        var settings = smartSelectionSettings
        mutation(&settings)
        smartSelectionSettings = SmartSelectionSettings(
            tolerance: settings.tolerance,
            sampleSize: settings.sampleSize,
            isAntiAliased: settings.isAntiAliased,
            isContiguous: settings.isContiguous,
            sampleSource: settings.sampleSource,
            selectionMode: settings.selectionMode
        )
    }

    func resetSmartSelectionSettings() {
        smartSelectionSettings = .stageOneDefault
    }

    @discardableResult
    func toggleSmartSelectionDisplayModeIfPossible(_ event: NSEvent) -> Bool {
        guard workspace.toolSession.activeTool == .smartSelection else { return false }
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard modifiers.isEmpty,
              event.keyCode == 36 || event.keyCode == 76,
              workspace.selection.inProgressShape == nil,
              !isRefiningSelection,
              workspace.selection.committedShape?.kind == .mask else {
            return false
        }
        smartSelectionDisplayMode = smartSelectionDisplayMode == .tint ? .marchingAnts : .tint
        syncSelectionOverlayProxy()
        showStatus(.init(
            kind: .info,
            message: smartSelectionDisplayMode == .tint
                ? "魔棒选区显示为半透明覆盖"
                : "魔棒选区显示为蚂蚁线",
            shortcutLabel: "Enter"
        ))
        return true
    }

    @discardableResult
    func applySmartSelectionThresholdShortcut(_ event: NSEvent) -> Bool {
        guard workspace.toolSession.activeTool == .smartSelection else { return false }
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard modifiers.isEmpty,
              let characters = event.charactersIgnoringModifiers,
              characters.count == 1,
              let digit = Int(characters),
              (0...9).contains(digit) else {
            return false
        }
        let percent = digit == 0 ? 100 : digit * 10
        setSmartSelectionTolerance(Int((Double(percent) * 2.55).rounded()))
        showStatus(.init(
            kind: .info,
            message: "魔棒容差已设为 \(smartSelectionSettings.tolerance)（\(percent)%）",
            shortcutLabel: characters
        ))
        return true
    }

    func fillAtPoint(_ point: CanvasPoint) {
        ideationBranchActivityHandler?()
        guard let layerID = bootstrap.interactionController.activeEditableLayerID() else {
            showStatus(.init(kind: .info, message: "当前图层已锁定"))
            return
        }

        do {
            guard finishBrushWorkBeforePixelEdit(reason: "fillAtPoint.makePlan") else { return }
            guard let surfaceID = bootstrap.layerSurfaceStore.surfaceID(for: layerID),
                  let destinationTexture = bootstrap.layerSurfaceStore.readTexture(for: surfaceID) else {
                showStatus(.init(kind: .error, message: "无法访问当前图层"))
                return
            }
            let topology = try composites.makeFillTopologyReference(for: fillSettings.sampleSource)
            guard topology.isAvailable else {
                showStatus(.init(kind: .info, message: "当前没有可见的填充参考图层"))
                return
            }
            let referenceTexture = topology.texture
            let fillPlan: BucketFillPlan?
            if let referenceTexture {
                fillPlan = try bootstrap.bucketFillEngine.makeReferencedFillPlan(
                    layerID: layerID,
                    destinationTexture: destinationTexture,
                    referenceTexture: referenceTexture,
                    at: point,
                    color: workspace.toolSession.selectedColor,
                    alphaLockEnabled: layerTransparentPixelLockEnabled(layerID),
                    selectionShape: workspace.selection.committedShape,
                    settings: fillSettings
                )
            } else {
                fillPlan = try bootstrap.bucketFillEngine.makeFillPlan(
                    layerID: layerID,
                    at: point,
                    color: workspace.toolSession.selectedColor,
                    alphaLockEnabled: layerTransparentPixelLockEnabled(layerID),
                    selectionShape: workspace.selection.committedShape,
                    layerSurfaceStore: bootstrap.layerSurfaceStore,
                    settings: fillSettings
                )
            }
            guard let fillPlan else {
                showStatus(.init(kind: .info, message: "填充无变化"))
                return
            }
            try applyBucketFillPlan(fillPlan, layerID: layerID, point: point)
        } catch {
            showStatus(.init(kind: .error, message: error.localizedDescription))
        }
    }

    func requestFillAtPoint(_ point: CanvasPoint) {
        ideationBranchActivityHandler?()
        guard !isBucketFillInProgress else { return }
        if fillSettings.closeGapPixels > 0 || fillSettings.expandPixels > 0 {
            guard ensureDocumentResourceBudget(
                additionalWorkingBytes: workspace.document.canvasSize.width * workspace.document.canvasSize.height * 40,
                action: "线稿填色"
            ) else { return }
        }
        guard finishBrushWorkBeforePixelEdit(reason: "requestFillAtPoint.makePlan") else { return }
        guard let layerID = bootstrap.interactionController.activeEditableLayerID() else {
            showStatus(.init(kind: .info, message: "当前图层已锁定"))
            return
        }
        let destinationKey = LayerResourceKey(layerID: layerID, kind: .content)
        guard let surfaceID = bootstrap.layerSurfaceStore.surfaceID(for: layerID),
              let frozenDestination = try? bootstrap.layerSurfaceStore.freezeRead(for: destinationKey) else {
            showStatus(.init(kind: .error, message: "无法访问当前图层"))
            return
        }

        let capturedRevision = canvasContentRevision
        let capturedSelectionRevision = selectionRevision
        let capturedLayerRevision = bootstrap.layerSurfaceStore.changeJournal(for: destinationKey).cursor
        let capturedColor = workspace.toolSession.selectedColor
        let capturedAlphaLock = layerTransparentPixelLockEnabled(layerID)
        let capturedSelection = workspace.selection.committedShape
        let capturedKnownTransparent = bootstrap.layerSurfaceStore.isKnownTransparent(layerID: layerID)
        let referenceTexture: MTLTexture?
        do {
            let topology = try composites.makeFillTopologyReference(for: fillSettings.sampleSource)
            guard topology.isAvailable else {
                showStatus(.init(kind: .info, message: "当前没有可见的填充参考图层"))
                return
            }
            referenceTexture = topology.texture
        } catch {
            showStatus(.init(kind: .error, message: error.localizedDescription))
            return
        }
        let engineBox = WorkspaceUncheckedBox(bootstrap.bucketFillEngine)
        let referenceTextureBox = referenceTexture.map(WorkspaceUncheckedBox.init)
        let capturedFillSettings = fillSettings
        let cancellation = WorkCancellation()
        bucketFillCancellation = cancellation

        bucketFillRequestID &+= 1
        let requestID = bucketFillRequestID
        isBucketFillInProgress = true
        showStatus(.init(kind: .info, message: referenceTexture == nil ? "正在填充区域…" : "正在按参考图层填充区域…"))

        bucketFillTask = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                Result {
                    if let referenceTextureBox {
                        try engineBox.value.makeReferencedFillPlan(
                            layerID: layerID,
                            destinationTexture: frozenDestination.texture,
                            referenceTexture: referenceTextureBox.value,
                            at: point,
                            color: capturedColor,
                            alphaLockEnabled: capturedAlphaLock,
                            selectionShape: capturedSelection,
                            settings: capturedFillSettings, cancellation: cancellation
                        )
                    } else {
                        try engineBox.value.makeFillPlan(
                            layerID: layerID,
                            texture: frozenDestination.texture,
                            at: point,
                            color: capturedColor,
                            alphaLockEnabled: capturedAlphaLock,
                            selectionShape: capturedSelection,
                            isKnownTransparent: capturedKnownTransparent,
                            settings: capturedFillSettings, cancellation: cancellation
                        )
                    }
                }
            }.value

            guard let self, self.bucketFillRequestID == requestID else { return }
            self.bucketFillTask = nil
            self.bucketFillCancellation = nil
            self.isBucketFillInProgress = false
            guard !Task.isCancelled else { return }

            guard
                self.canvasContentRevision == capturedRevision,
                self.selectionRevision == capturedSelectionRevision,
                !self.hasPendingBrushEdits,
                self.bootstrap.interactionController.activeEditableLayerID() == layerID,
                self.layerTransparentPixelLockEnabled(layerID) == capturedAlphaLock,
                self.bootstrap.layerSurfaceStore.changeJournal(for: destinationKey).cursor == capturedLayerRevision,
                self.bootstrap.layerSurfaceStore.readTexture(for: surfaceID) === frozenDestination.texture
            else {
                self.showStatus(.init(kind: .info, message: "画布已变化，已取消本次填充"))
                return
            }

            do {
                guard let fillPlan = try result.get() else {
                    self.showStatus(.init(kind: .info, message: "填充无变化"))
                    return
                }
                try self.applyBucketFillPlan(fillPlan, layerID: layerID, point: point)
            } catch {
                self.showStatus(.init(kind: .error, message: error.localizedDescription))
            }
        }
    }

    func cancelBucketFill() {
        bucketFillCancellation?.cancel()
        bucketFillCancellation = nil
        bucketFillTask?.cancel()
        bucketFillTask = nil
        bucketFillRequestID &+= 1
        isBucketFillInProgress = false
        showStatus(.init(kind: .info, message: "已取消填充，画布未改变"))
    }

    private func applyBucketFillPlan(
        _ fillPlan: BucketFillPlan,
        layerID: LayerID,
        point: CanvasPoint
    ) throws {
        let captureMode: HistoryCaptureMode
#if DEBUG
        captureMode = debugFillAtPointHistoryCaptureModeOverride ?? .inPlaceChangedLayers([layerID])
#else
        captureMode = .inPlaceChangedLayers([layerID])
#endif

        let auditContext = HistoryEligibilityAuditContext(
            operationKind: "fillAtPoint",
            candidateChangedLayerIDs: [layerID],
            candidateChangedLayerIDsKnown: true,
            comparisonWorkspace: captureHistoryEligibilityComparisonWorkspace()
        )
        let document = bootstrap.workspaceStore.state.document
        let workingBytes = document.canvasSize.width * document.canvasSize.height * document.colorStandard.pixelFormat.encoding.bytesPerPixel
        guard ensureDocumentResourceBudget(additionalWorkingBytes: workingBytes, action: "准备填充图层") else { return }
        try bootstrap.bucketFillEngine.apply(fillPlan, layerSurfaceStore: bootstrap.layerSurfaceStore) {
            let history = bootstrap.historyController
            let snapshots: [LayerHistorySnapshot]
            if document.layer(layerID)?.mask != nil {
                let region = PixelRegion(originX: fillPlan.destinationX, originY: fillPlan.destinationY,
                    width: fillPlan.restoreSnapshot.width, height: fillPlan.restoreSnapshot.height)
                snapshots = try history.snapshots(for: layerID, region: region)
            } else {
                snapshots = [fillPlan.historySnapshot]
            }
            try history.captureCheckpoint(captureMode: captureMode, providedLayerSnapshots: snapshots, auditContext: auditContext)
        }
        thumbnails.invalidate(layerID)
        bootstrap.strokeEngine.resetBrushPipelineState()
        clearRecentBrushAdjustmentState()
        refresh(invalidatedLayerIDs: [layerID])
        noteCanvasContentChanged(changedLayerIDs: [layerID])
        recordDrawingActivityIfNeeded()
        showStatus(.init(kind: .success, message: "已填充区域"))
        relayIdeationOperation(.fillAtPoint(point))
    }
}
