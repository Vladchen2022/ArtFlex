@preconcurrency import Metal

@MainActor
final class WorkspaceComposites {
    private let workspaceStore: WorkspaceStore
    private let strokeEngine: MetalStrokeEngine
    private let layerSurfaceStore: StageOneLayerSurfaceStore
    private let canvasCompositeRenderer: CanvasCompositeRenderer
    private let textureSerializer: LayerTextureSerializer

    init(
        workspaceStore: WorkspaceStore,
        strokeEngine: MetalStrokeEngine,
        layerSurfaceStore: StageOneLayerSurfaceStore,
        canvasCompositeRenderer: CanvasCompositeRenderer,
        textureSerializer: LayerTextureSerializer
    ) {
        self.workspaceStore = workspaceStore
        self.strokeEngine = strokeEngine
        self.layerSurfaceStore = layerSurfaceStore
        self.canvasCompositeRenderer = canvasCompositeRenderer
        self.textureSerializer = textureSerializer
    }

    func makeVisibleCompositeTexture() throws -> MTLTexture {
        try makeVisibleCompositeTexture(waitUntilCompleted: true)
    }

    func makeVisibleCompositeTexture(
        waitUntilCompleted: Bool,
        includesLiveBrushContent: Bool = false
    ) throws -> MTLTexture {
        try makeCompositeTexture(
            document: workspaceStore.state.document,
            waitUntilCompleted: waitUntilCompleted,
            includesLiveBrushContent: includesLiveBrushContent
        )
    }

    private func makeReferenceCompositeTextureIfNeeded() throws -> MTLTexture? {
        let document = workspaceStore.state.document
        guard document.layers.contains(where: \.isReference) else { return nil }
        let referenceLayers = VisibleLayerStack(document).layers.filter(\.isReference)
        guard !referenceLayers.isEmpty else { return nil }
        return try makeCompositeTexture(layers: referenceLayers, document: document, waitUntilCompleted: true)
    }

    func makeFillTopologyReference(
        for source: FillSampleSource
    ) throws -> (texture: MTLTexture?, isAvailable: Bool) {
        switch source {
        case .automatic:
            return (try makeReferenceCompositeTextureIfNeeded(), true)
        case .currentLayer:
            return (nil, true)
        case .allVisibleLayers:
            return (try makeVisibleCompositeTexture(), true)
        case .markedReferenceLayers:
            let texture = try makeReferenceCompositeTextureIfNeeded()
            return (texture, texture != nil)
        }
    }

    func makeCompositeTexture(
        layers: [LayerRecord]? = nil,
        document: ArtDocument,
        waitUntilCompleted: Bool,
        includesLiveBrushContent: Bool = false
    ) throws -> MTLTexture {
        let composite = try submitComposite(
            layers: layers, document: document, includesLiveBrushContent: includesLiveBrushContent
        )
        return waitUntilCompleted ? try composite.completedTexture() : composite.texture
    }

    func submitComposite(
        layers: [LayerRecord]? = nil,
        document: ArtDocument,
        includesLiveBrushContent: Bool
    ) throws -> CanvasCompositeSubmission {
        let plan = try CanvasCompositeInputPlan.make(
            document: document,
            orderedLayers: layers,
            textureForLayer: { layerID in
                // Recording may include adjustable strokes without committing them to history.
                if includesLiveBrushContent, let live = strokeEngine.displayTexture(for: layerID) {
                    return live
                }
                return layerSurfaceStore.surfaceID(for: layerID)
                    .flatMap(layerSurfaceStore.readTexture(for:))
            },
            enabledMaskTextureForLayer: layerSurfaceStore.readMaskTexture(for:)
        )
        return try canvasCompositeRenderer.submit(
            plan, size: document.canvasSize, pixelFormat: document.colorStandard.pixelFormat.encoding.metalPixelFormat
        )
    }

    func makeVisibleCompositeSnapshot() throws -> LayerTextureSnapshot {
        let targetTexture = try makeVisibleCompositeTexture()
        return try textureSerializer.snapshot(texture: targetTexture)
    }

}
