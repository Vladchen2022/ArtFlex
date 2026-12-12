import ArtFlexPolicies
import ArtFlexLifecycle
import AppKit
@preconcurrency import Metal

extension WorkspaceViewModel {
    func resetTransientDocumentInteractionsForReplacement() {
        momentaryTools.discard()
        historyNavigator.reset()
        historyPreviewImageTask?.cancel()
        editingSessions.disposeForReplacement()
        colorProofProfile = nil
        paintingBlocker = nil
        historyPreviewImages = [:]

        rasterExport.dismissRasterExportSheet()
        imagePaletteExtractor.cancel()
        cancelBlockReferenceInteraction()
        blockReferenceWorkflow = .init()
        blockReferenceEditorState = .init()
        lassoSamplingDebugPoints = []
        isGeneratorRegionSelectionArmed = false
        isGeneratorStrokeModeEnabled = false
        generatorStrokeSession = .init()
    }

    func createNewCanvas(
        name: String = "未命名",
        canvasSize: CanvasSize,
        resolutionDPI: Int,
        pixelFormat: ArtPixelFormat = .rgba8,
        colorSpace: ArtColorSpace = .sRGB
    ) {
        let simpleProfile = newCanvasSimpleProfile
        if let createDocumentInNewSession {
            createDocumentInNewSession(name, canvasSize, resolutionDPI, pixelFormat, colorSpace, simpleProfile)
            return
        }
        createNewCanvas(
            name: name,
            canvasSize: canvasSize,
            resolutionDPI: resolutionDPI,
            pixelFormat: pixelFormat, colorSpace: colorSpace,
            decisionOverride: nil,
            usesSingleLayer: simpleProfile != nil,
            simpleProfileToEnter: simpleProfile
        )
    }

    func createNewCanvasDiscardingUnsavedChanges(
        name: String = "未命名",
        canvasSize: CanvasSize,
        resolutionDPI: Int,
        pixelFormat: ArtPixelFormat = .rgba8,
        colorSpace: ArtColorSpace = .sRGB,
        usesSingleLayer: Bool = false
    ) {
        createNewCanvas(
            name: name,
            canvasSize: canvasSize,
            resolutionDPI: resolutionDPI,
            pixelFormat: pixelFormat, colorSpace: colorSpace,
            decisionOverride: .discard,
            usesSingleLayer: usesSingleLayer
        )
    }

    private func createNewCanvas(
        name: String,
        canvasSize: CanvasSize,
        resolutionDPI: Int,
        pixelFormat: ArtPixelFormat,
        colorSpace: ArtColorSpace,
        decisionOverride: NewCanvasCreationDecision?,
        usesSingleLayer: Bool = false,
        simpleProfileToEnter: SimplePaintingProfile? = nil
    ) {
        guard !documentSession.isTransitionPending,
              canBeginDocumentPersistence(action: "新建画布") else { return }
        guard colorSpace != .extendedSRGB || pixelFormat == .rgba16Float else {
            showStatus(.init(kind: .error, message: "广色域画稿需要 16F 颜色精度")); return
        }
        let capacity = canvasCapacityPolicy.assess(canvasSize, pixelFormat: pixelFormat)
        guard capacity.isSupported else {
            showStatus(.init(
                kind: .error,
                message: capacity.rejectionReason ?? "当前画布尺寸超出安全上限"
            ))
            return
        }
        pauseDrawingStatsTracking()
        guard resolveColorAdjustmentSessionIfNeeded(reason: .documentOpen) else { return }
        guard resolveCurveAdjustmentSessionIfNeeded(reason: .documentOpen) else { return }
        resolveTransformSession(reason: .documentOpen)

        guard let decision = decisionOverride else {
            continueAfterUnsavedChanges(detail: "创建新画布前，要先保存当前内容吗？") { [weak self] allowed in
                guard let self, allowed else { return }
                self.createNewCanvas(name: name, canvasSize: canvasSize, resolutionDPI: resolutionDPI, pixelFormat: pixelFormat,
                                     colorSpace: colorSpace, decisionOverride: .discard, usesSingleLayer: usesSingleLayer,
                                     simpleProfileToEnter: simpleProfileToEnter)
            }
            return
        }
        switch decision {
        case .cancel:
            return
        case .save:
            saveProject { [weak self] saved in
                guard let self, saved else { return }
                self.createNewCanvas(name: name, canvasSize: canvasSize, resolutionDPI: resolutionDPI, pixelFormat: pixelFormat,
                                     colorSpace: colorSpace, decisionOverride: .discard, usesSingleLayer: usesSingleLayer,
                                     simpleProfileToEnter: simpleProfileToEnter)
            }
            return
        case .discard:
            guard flushBrushEditingBoundary(reason: "createNewCanvas.discard") else { return }
            break
        }

        let now = Date()
        let layers = usesSingleLayer ? [LayerRecord.stageOneDefault()] : ArtDocument.stageOneDefaultLayers()
        var resetToolSession = workspaceForNewDocumentSession.toolSession
        resetToolSession.brush.size = ToolSessionState.stageOneDefault.brush.size
        resetToolSession.brush.opacity = BrushSettings.stageOneDefault.opacity
        resetToolSession.washOilPaintReservoir()
        let document = ArtDocument(
            metadata: DocumentMetadata(
                name: name,
                createdAt: now,
                updatedAt: now,
                resolutionDPI: resolutionDPI
            ),
            canvasSize: canvasSize,
            colorStandard: colorSpace == .extendedSRGB ? .wideGamut : pixelFormat == .rgba16Float ? .highPrecision : .stageOneDefault,
            layers: layers,
            activeLayerID: layers.last?.id ?? layers[0].id
        )

        let newWorkspace = WorkspaceState(
            document: document,
            toolSession: resetToolSession,
            colorPanel: workspace.colorPanel,
            brushLibrary: workspace.brushLibrary,
            patternLibrary: workspace.patternLibrary,
            textureFillLibrary: workspace.textureFillLibrary,
            blockReferenceModuleLibrary: workspace.blockReferenceModuleLibrary,
            tipImageLibrary: workspace.tipImageLibrary,
            generator: workspace.generator,
            viewport: .stageOneDefault,
            selection: .empty
        )

        let preparedSurfaces = bootstrap.layerSurfaceStore.sharedCopy()
        preparedSurfaces.reset()
        do {
            try preparedSurfaces.requireTextures(for: document, metal: bootstrap.metalContext)
            try Self.seedDefaultBackground(for: document, surfaces: preparedSurfaces, metal: bootstrap.metalContext)
        } catch { showStatus(.init(kind: .error, message: error.localizedDescription)); return }
        if isSimplePainting { restoreRegularPaintingTools() }
        timelapseRecorder.stopRecording()
        resetTransientDocumentInteractionsForReplacement()
        resetSnapshotToolState(resumeTimelapseIfNeeded: false)
        perspectiveGuideMatchState = .init()
        bootstrap.workspaceStore.replaceState(newWorkspace)
        bootstrap.layerSurfaceStore.adoptContents(of: preparedSurfaces)
        bootstrap.textureSerializer.purgeStagingTextures(exceeding: newWorkspace.document.canvasSize)
        publishDocumentReplacementRenderState()
        bootstrap.historyController.resetHistory()

        hasUnsavedChanges = true
        dismissNewCanvasSheet()
        syncTimelapseDocumentContext()
        syncDrawingStatsDocumentContext()
        showStatus(.init(kind: .success, message: "已创建新画布：\(canvasSize.width)×\(canvasSize.height)"))
        refresh()
        if let simpleProfileToEnter { _ = enterSimplePainting(simpleProfileToEnter) }
    }

    /// Publishes one rendering boundary after replacing the workspace and all layer
    /// textures. A normal redraw revision is insufficient because an existing Metal
    /// view can retain surface identifiers from the former document.
    func publishDocumentReplacementRenderState() {
        bootstrap.strokeEngine.resetBrushPipelineState()
        clearRecentBrushAdjustmentState()
        invalidateWholeLayerInteractionBoundsCache()
        documentChangeRevision &+= 1
        canvasContentRevision = documentChangeRevision
        strokeResetToken &+= 1
        documentSession.didReplaceDocument()
    }

    func seedDefaultBackgroundLayerIfNeeded(for document: ArtDocument) {
        do { try Self.seedDefaultBackground(for: document, surfaces: bootstrap.layerSurfaceStore, metal: bootstrap.metalContext) }
        catch { showStatus(.init(kind: .error, message: error.localizedDescription)) }
    }

    private static func seedDefaultBackground(for document: ArtDocument, surfaces: StageOneLayerSurfaceStore,
                                             metal: MetalDeviceContext) throws {
        guard let background = document.layers.first(where: { $0.name == LayerRecord.defaultBackgroundLayerName }) else { return }
        guard surfaces.fillContentTexture(for: background.id, value: 1, metal: metal) else {
            throw CanvasResourceError(message: "无法初始化背景；画稿未改变")
        }
        surfaces.markContentUnknown(for: background.id)
    }

    static func makeSceneSnapshot(
        workspace: WorkspaceState,
        bootstrap: AppBootstrap,
        canvasContentRevision: UInt64,
        selectionRevision: UInt64,
        viewportRevision: UInt64
    ) -> CanvasSceneSnapshot {
        let surfaces = bootstrap.layerSurfaceStore.surfaceRecords(for: workspace.document)
        let activeSurface = surfaces.first { $0.layerID == workspace.document.activeLayerID }
        var renderDocument = workspace.document
        renderDocument.perspectiveGuide = nil
        renderDocument.blockReferenceScene = nil

        return CanvasSceneSnapshot(
            renderSnapshot: CanvasRenderSnapshot(
                document: renderDocument,
                viewport: workspace.viewport,
                canvasContentRevision: canvasContentRevision,
                viewportRevision: viewportRevision
            ),
            layerSurfaces: surfaces,
            activeLayerSurfaceID: activeSurface?.surfaceID,
            selectionShape: workspace.selection.committedShape,
            selectionRevision: selectionRevision
        )
    }

    private enum NewCanvasCreationDecision {
        case save
        case discard
        case cancel
    }

    static func normalizeLegacySelectionIfNeeded(in workspaceStore: WorkspaceStore) {
        let selection = workspaceStore.state.selection
        let hasLegacyCommittedSelection = selection.committedShape?.kind == .composite
        let hasLegacyInProgressSelection = selection.inProgressShape?.kind == .mask || selection.inProgressShape?.kind == .composite
        guard hasLegacyCommittedSelection || hasLegacyInProgressSelection else {
            return
        }

        workspaceStore.updateSelection { state in
            state = .empty
        }
    }
}
