import ArtFlexPolicies
import ArtFlexLifecycle
import AppKit
@preconcurrency import Metal

// Narrow document transaction boundary; content models, capture, rendering and editor UI are separate.
extension WorkspaceViewModel {
    var editableLayerDraft: EditableLayerDraft? {
        get { editingSessions.editableLayerDraft }
        set { editingSessions.editableLayerDraft = newValue }
    }

    private(set) var isPreparingDocumentEdit: Bool {
        get { editingSessions.isPreparingDocumentEdit }
        set { editingSessions.isPreparingDocumentEdit = newValue }
    }

    func cancelDocumentPreparation() {
        documentPreparation.cancel()
        isPreparingDocumentEdit = false
    }

    func prepareDocumentEdit<Value: Sendable>(workingBytes: Int, message: String,
        operation: @escaping @Sendable (WorkCancellation) throws -> Value,
        publish: @escaping @MainActor (Value) -> Void) {
        guard !documentPreparation.isRunning else { return }
        do {
            refreshProcessResourceUsage()
            let reservation = try bootstrap.textureSerializer.reserveWorkingMemory(bytes: workingBytes)
            let version = documentSession.version
            isPreparingDocumentEdit = true
            showStatus(.init(kind: .info, message: message))
            documentPreparation.submit { cancellation in
                try withExtendedLifetime(reservation) { try operation(cancellation) }
            } completion: { [weak self] result in
                _ = reservation
                guard let self else { return }
                self.isPreparingDocumentEdit = false
                guard self.documentSession.version == version else {
                    self.showStatus(.init(kind: .info, message: "画稿已改变，已丢弃过期操作")); return
                }
                switch result {
                case .success(let value): publish(value)
                case .failure(let error): self.showStatus(.init(kind: .error, message: error.localizedDescription))
                }
            }
        } catch { showStatus(.init(kind: .error, message: error.localizedDescription)) }
    }

    func setEditableContent(_ content: EditableLayerContent?, layerID: LayerID) {
        bootstrap.workspaceStore.updateDocument { document in
            if let index = document.layers.firstIndex(where: { $0.id == layerID }) {
                document.layers[index].editableContent = content
            }
        }
    }

    func prepareGradientApplication(_ command: MTLCommandBuffer, layerID: LayerID,
        sourceTexture: MTLTexture, resultTexture: MTLTexture, tool: ToolKind,
        successMessage: String, failureMessage: String, geometry: EditableGradientFill.Geometry) {
        guard retainsEditableFillParameters else {
            commitGradientApplication(command, layerID: layerID, sourceTexture: sourceTexture, resultTexture: resultTexture,
                tool: tool, successMessage: successMessage, failureMessage: failureMessage)
            return
        }
        let fill = EditableGradientFill(geometry: geometry, settings: gradientRenderSettings, color: gradientPreviewColor,
            selection: workspace.selection.committedShape, jitter: displayedPaintJitterAmount,
            contrast: displayedPaintContrastAmount, distortion: workspace.toolSession.brush.jitterAmount,
            alphaLocked: layerTransparentPixelLockEnabled(layerID))
        guard let frozen = try? bootstrap.layerSurfaceStore.freezeRead(for: .init(layerID: layerID, kind: .content)) else { return }
        let input = WorkspaceUncheckedBox((command, sourceTexture, resultTexture, bootstrap.textureSerializer))
        prepareDocumentEdit(workingBytes: sourceTexture.width * sourceTexture.height * workspace.document.colorStandard.pixelFormat.encoding.bytesPerPixel * 3,
            message: "正在保留渐变源素材，可按 Esc 取消") { cancellation in
                try cancellation.check()
                let content = try EditableLayerContent(source: .init(snapshot: input.value.3.snapshot(texture: frozen.texture)), operation: .gradient(fill))
                try cancellation.check()
                return content
            } publish: { [weak self] content in
                self?.commitGradientApplication(input.value.0, layerID: layerID, sourceTexture: input.value.1,
                    resultTexture: input.value.2, tool: tool, successMessage: successMessage,
                    failureMessage: failureMessage, editableContent: content)
            }
    }

    func beginEditableLayer(_ layerID: LayerID) {
        guard !isWorkflowAdjustmentActive, finishBrushWorkBeforePixelEdit(reason: "editableLayer.begin"),
              let layer = workspace.document.layer(layerID), layer.isPaintLayer, !layer.isAdjustmentLayer,
              !workspace.document.isLayerEffectivelyLocked(layerID),
              let surface = bootstrap.layerSurfaceStore.surfaceID(for: layerID),
              let texture = bootstrap.layerSurfaceStore.readTexture(for: surface) else { return }
        let version = documentSession.version
        let sourceID = ObjectIdentifier(texture)
        let install: (EditableLayerContent) -> Void = { [weak self] content in
            guard let self, self.documentSession.version == version,
                  self.bootstrap.layerSurfaceStore.readTexture(for: surface).map(ObjectIdentifier.init) == sourceID,
                  self.ensureDocumentResourceBudget(additionalEditableSources: content.assets, action: "编辑源素材") else { return }
            self.installEditableLayerDraft(content, layerID: layerID, surface: surface, sourceID: sourceID, version: version)
        }
        if let content = layer.editableContent { install(content); return }
        guard let frozen = try? bootstrap.layerSurfaceStore.freezeRead(for: .init(layerID: layerID, kind: .content)) else { return }
        let serializer = WorkspaceUncheckedBox(bootstrap.textureSerializer)
        prepareDocumentEdit(workingBytes: texture.width * texture.height * workspace.document.colorStandard.pixelFormat.encoding.bytesPerPixel * 3,
            message: "正在准备源素材，可按 Esc 取消") { cancellation in
                try cancellation.check()
                let source = try EditableImageSource(snapshot: serializer.value.snapshot(texture: frozen.texture))
                try cancellation.check()
                return EditableLayerContent(source: source, operation: .image(.init()))
            } publish: { install($0) }
    }

    private func installEditableLayerDraft(_ content: EditableLayerContent, layerID: LayerID,
                                          surface: LayerSurfaceID, sourceID: ObjectIdentifier, version: DocumentVersion) {
            editableLayerDraft = EditableLayerDraft(layerID: layerID, content: content, canvas: workspace.document.canvasSize,
                renderer: EditableLayerRenderer(metal: bootstrap.metalContext, serializer: bootstrap.textureSerializer), serializer: bootstrap.textureSerializer,
                retainedBounds: workspace.document.cropRetention?.fullBounds,
                makeImage: { SnapshotPreview.snapshotImage(from: $0, maxDimension: 600, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!) }
            ) { [weak self] content, result, retained in
                guard let self, self.documentSession.version == version,
                      self.bootstrap.layerSurfaceStore.readTexture(for: surface).map(ObjectIdentifier.init) == sourceID else {
                    self?.showStatus(.init(kind: .error, message: "图层已改变，本次参数尚未应用")); return false
                }
                guard self.checkpointHistoryIfPossible(operationKind: "editableLayer.apply", candidateChangedLayerIDs: [layerID],
                    captureMode: .inPlaceChangedLayers([layerID])) else { return false }
                self.bootstrap.layerSurfaceStore.swapTexture(for: surface, with: result)
                self.setEditableContent(content, layerID: layerID)
                if let retained {
                    self.bootstrap.workspaceStore.updateDocument { document in
                        document.cropRetention?.tiles.removeAll { $0.key == .init(layerID: layerID, kind: .content) }
                        document.cropRetention?.tiles.append(contentsOf: retained)
                    }
                }
                self.bootstrap.strokeEngine.resetBrushPipelineState()
                self.thumbnails.invalidate(layerID)
                self.noteCanvasContentChanged(changedLayerIDs: [layerID])
                self.refresh(invalidatedLayerIDs: [layerID])
                self.showStatus(.init(kind: .success, message: "已应用可编辑图层，可从图层菜单继续修改"))
                return true
            }
    }

    func rasterizeEditableLayer(_ layerID: LayerID) {
        guard !isWorkflowAdjustmentActive, workspace.document.layer(layerID)?.editableContent != nil,
              !workspace.document.isLayerEffectivelyLocked(layerID),
              checkpointHistoryIfPossible(operationKind: "editableLayer.rasterize", candidateChangedLayerIDs: [],
                  captureMode: .topologyDelta(changedLayerIDs: [])) else { return }
        setEditableContent(nil, layerID: layerID)
        noteCanvasContentChanged(changedLayerIDs: [])
        refresh(invalidatedLayerIDs: [layerID])
        showStatus(.init(kind: .success, message: "已栅格化，当前像素保持不变；撤销可恢复编辑参数"))
    }
}
