import AppKit

extension WorkspaceViewModel {
    private var selectionPreviewRequest: UUID {
        get { editingSessions.selectionPreviewRequest }
        set { editingSessions.selectionPreviewRequest = newValue }
    }

    var selectionRefinementDraft: SelectionRefinementDraft? {
        get { editingSessions.selectionRefinementDraft }
        set { editingSessions.selectionRefinementDraft = newValue }
    }

    func moveSelectionPreview(by deltaX: Double, deltaY: Double) {
        ideationBranchActivityHandler?()
        guard let base = selectionMoveBaseShape else { return }
        selectionMoveAccumulatedDelta.x += deltaX
        selectionMoveAccumulatedDelta.y += deltaY
        let dx = selectionMoveAccumulatedDelta.x
        let dy = selectionMoveAccumulatedDelta.y
        _ = base
        selectionMovePreviewOffset = CanvasPoint(x: dx, y: dy)
        refreshSelectionOverlayOnly()
        relayIdeationOperation(.moveSelectionPreview(deltaX: deltaX, deltaY: deltaY))
    }

    func commitSelectionMove() {
        ideationBranchActivityHandler?()
        guard
            let base = selectionMoveBaseShape,
            selectionMoveAccumulatedDelta.x != 0 || selectionMoveAccumulatedDelta.y != 0
        else {
            selectionMoveBaseShape = nil
            selectionMoveAccumulatedDelta = CanvasPoint(x: 0, y: 0)
            selectionMovePreviewOffset = CanvasPoint(x: 0, y: 0)
            return
        }
        let dx = base.kind == .mask ? selectionMoveAccumulatedDelta.x.rounded() : selectionMoveAccumulatedDelta.x
        let dy = base.kind == .mask ? selectionMoveAccumulatedDelta.y.rounded() : selectionMoveAccumulatedDelta.y
        selectionMoveBaseShape = nil
        selectionMoveAccumulatedDelta = CanvasPoint(x: 0, y: 0)
        selectionMovePreviewOffset = CanvasPoint(x: 0, y: 0)
        guard dx != 0 || dy != 0,
              bootstrap.workspaceStore.state.selection.committedShape == base else {
            refreshSelectionOverlayOnly()
            return
        }
        let moved = base.translatedBy(x: dx, y: dy)
        let nextShape = moved.clamped(to: workspace.document.canvasSize).isEmpty ? nil : moved
        guard nextShape != base,
              checkpointSelectionChangeIfPossible(previousCommittedShape: base) else {
            refreshSelectionOverlayOnly()
            return
        }
        bootstrap.workspaceStore.updateSelection { selection in
            selection.committedShape = nextShape
        }
        refreshLightweight()
        relayIdeationOperation(.commitSelectionMove)
    }

    func clearSelection() {
        cancelSelectionRefinementPreview()
        switch transformState.clearBehavior() {
        case .apply:
            applySelectionTransform(clearSelectionAfterApply: true)
            return
        case .cancel:
            cancelSelectionTransform(clearSelectionAfterCancel: true)
            return
        case .none:
            break
        }

        let hadSelection = workspace.selection.displayRect != nil
        if hadSelection {
            guard flushBrushEditingBoundary(reason: "clearSelection") else { return }
            guard checkpointSelectionChangeIfPossible(
                previousCommittedShape: workspace.selection.committedShape
            ) else { return }
        }
        rasterJobs.cancel()
        editingSessions.lasso = LassoSamples()
        lassoSamplingDebugPoints = []
        samePathPreviewDebugShape = nil
        samePathCommittedDebugShape = nil
        bootstrap.workspaceStore.updateSelection { selection in
            selection = .empty
        }

        refresh()
        showStatus(.init(kind: .info, message: "已清除选区"))
    }

    func selectAllCanvas() {
        guard !isTransformingSelection else {
            showStatus(.init(kind: .info, message: "请先应用或取消变形"))
            return
        }
        let previousSelection = bootstrap.workspaceStore.state.selection.committedShape
        guard let fullCanvas = SelectionRefinement.fullCanvasShape(
            canvasSize: workspace.document.canvasSize
        ), previousSelection != fullCanvas else {
            return
        }
        guard checkpointSelectionChangeIfPossible(previousCommittedShape: previousSelection) else { return }
        rasterJobs.cancel()
        bootstrap.workspaceStore.updateSelection { selection in
            selection.committedShape = fullCanvas
            selection.inProgressShape = nil
            selection.anchorPoint = nil
            selection.activeKind = nil
            selection.activeCombineMode = .replace
        }
        refreshLightweight()
        showStatus(.init(kind: .success, message: "已全选画布"))
    }

    func invertSelection() {
        refineSelection(.init(kind: .invert))
    }

    func expandSelection(radiusPixels: Int) {
        refineSelection(.init(kind: .expand, radiusPixels: radiusPixels))
    }

    func contractSelection(radiusPixels: Int) {
        refineSelection(.init(kind: .contract, radiusPixels: radiusPixels))
    }

    private func refineSelection(_ request: SelectionRefinementRequest) {
        guard !isTransformingSelection else {
            showStatus(.init(kind: .info, message: "请先应用或取消变形"))
            return
        }
        if request.kind != .invert, request.radiusPixels < 1 {
            showStatus(.init(kind: .info, message: "调整半径必须大于 0"))
            return
        }

        let capturedSelection = bootstrap.workspaceStore.state.selection.committedShape
        if request.kind != .invert, capturedSelection == nil {
            showStatus(.init(kind: .info, message: "没有可调整的选区"))
            return
        }

        guard flushBrushEditingBoundary(reason: "refineSelection") else { return }
        let capturedCanvasSize = workspace.document.canvasSize
        showStatus(.init(kind: .info, message: "正在调整选区…"))

        rasterJobs.submit(.refinement) { _ in
            switch request.kind {
            case .invert:
                return SelectionRefinement.inverted(
                    capturedSelection,
                    canvasSize: capturedCanvasSize
                )
            case .expand:
                guard let capturedSelection else { return nil }
                return SelectionRefinement.expanded(
                    capturedSelection,
                    canvasSize: capturedCanvasSize,
                    radiusPixels: request.radiusPixels
                )
            case .contract:
                guard let capturedSelection else { return nil }
                return SelectionRefinement.contracted(
                    capturedSelection,
                    canvasSize: capturedCanvasSize,
                    radiusPixels: request.radiusPixels
                )
            case .feather:
                return nil
            }
        } publish: { [weak self] result in
            guard let self else { return }
            guard self.bootstrap.workspaceStore.state.selection.committedShape == capturedSelection else { return }
            guard let result else {
                if request.kind == .contract, capturedSelection != nil {
                    guard self.checkpointSelectionChangeIfPossible(previousCommittedShape: capturedSelection) else { return }
                    self.bootstrap.workspaceStore.updateSelection { selection in
                        selection = .empty
                    }
                    self.refreshLightweight()
                    self.showStatus(.init(kind: .success, message: "选区已收缩为空"))
                } else {
                    self.showStatus(.init(kind: .info, message: "选区无变化"))
                }
                return
            }

            guard result != capturedSelection else {
                self.showStatus(.init(kind: .info, message: "选区无变化"))
                return
            }
            guard self.checkpointSelectionChangeIfPossible(previousCommittedShape: capturedSelection) else { return }
            self.bootstrap.workspaceStore.updateSelection { selection in
                selection.committedShape = result
                selection.inProgressShape = nil
                selection.anchorPoint = nil
                selection.activeKind = nil
                selection.activeCombineMode = .replace
            }
            self.refreshLightweight()
            let actionName = switch request.kind {
            case .invert: "反选"
            case .expand: "扩展"
            case .contract: "收缩"
            case .feather: "羽化"
            }
            self.showStatus(.init(
                kind: .success,
                message: request.kind == .invert ? "已反选" : "已\(actionName)选区 \(request.radiusPixels) px"
            ))
        }
    }

    func featherSelection(radiusPixels: Int) {
        guard !isTransformingSelection else {
            showStatus(.init(kind: .info, message: "请先应用或取消变形"))
            return
        }
        guard (1...512).contains(radiusPixels) else {
            showStatus(.init(kind: .info, message: "羽化半径必须在 1–512 像素之间"))
            return
        }
        guard let capturedSelection = bootstrap.workspaceStore.state.selection.committedShape else {
            showStatus(.init(kind: .info, message: "没有可羽化的选区"))
            return
        }

        guard flushBrushEditingBoundary(reason: "featherSelection") else { return }
        let capturedCanvasSize = workspace.document.canvasSize
        showStatus(.init(kind: .info, message: "正在羽化选区…"))

        rasterJobs.submit(.refinement) { _ in
            Result {
                try SelectionMaskRasterizer.featheredSelectionShape(
                    capturedSelection,
                    canvasSize: capturedCanvasSize,
                    radiusPixels: radiusPixels
                )
            }
        } publish: { [weak self] result in
            guard let self else { return }
            guard self.bootstrap.workspaceStore.state.selection.committedShape == capturedSelection else { return }

            do {
                let featheredSelection = try result.get()
                guard featheredSelection != capturedSelection else {
                    self.showStatus(.init(kind: .info, message: "选区无变化"))
                    return
                }
                guard self.checkpointSelectionChangeIfPossible(previousCommittedShape: capturedSelection) else { return }
                self.bootstrap.workspaceStore.updateSelection { selection in
                    selection.committedShape = featheredSelection
                    selection.inProgressShape = nil
                    selection.anchorPoint = nil
                    selection.activeKind = nil
                    selection.activeCombineMode = .replace
                }
                self.refreshLightweight()
                self.showStatus(.init(kind: .success, message: "已羽化选区 \(radiusPixels) px"))
            } catch {
                self.showStatus(.init(kind: .error, message: error.localizedDescription))
            }
        }
    }
}

extension WorkspaceViewModel {
    func beginSelectionRefinementPreview(_ kind: SelectionRefinementKind) {
        guard !isSimplePainting else { return }
        guard !isTransformingSelection, !isHistoryNavigating,
              let source = workspace.selection.committedShape else { return }
        guard flushBrushEditingBoundary(reason: "selectionPreview") else { return }
        cancelSelectionRefinementPreview()
        selectionRefinementDraft = .init(source: source, generation: documentRenderGeneration, kind: kind, preview: source)
        updateSelectionRefinementPreview(radius: 16)
    }

    func updateSelectionRefinementPreview(radius: Int) {
        guard var draft = selectionRefinementDraft else { return }
        draft.radius = min(max(radius, 0), 512)
        draft.isComputing = true
        draft.error = nil
        selectionRefinementDraft = draft
        let request = UUID()
        selectionPreviewRequest = request
        let source = draft.source, kind = draft.kind, value = draft.radius
        let size = workspace.document.canvasSize
        selectionPreviewCoordinator.submit { token in
            try token.check()
            if value == 0 && kind != .invert { return source }
            switch kind {
            case .feather: return try SelectionMaskRasterizer.featheredSelectionShape(source, canvasSize: size, radiusPixels: value, cancellation: token)
            case .expand: return SelectionRefinement.expanded(source, canvasSize: size, radiusPixels: value, cancellation: token)
            case .contract: return SelectionRefinement.contracted(source, canvasSize: size, radiusPixels: value, cancellation: token)
            case .invert: return SelectionRefinement.inverted(source, canvasSize: size, cancellation: token)
            }
        } completion: { [weak self] result in
            guard let self, self.selectionPreviewRequest == request,
                  self.selectionRefinementDraft?.generation == self.documentRenderGeneration else { return }
            self.selectionRefinementDraft?.isComputing = false
            switch result {
            case .success(let shape): self.selectionRefinementDraft?.preview = shape
            case .failure(let error): self.selectionRefinementDraft?.error = error.localizedDescription
            }
            self.syncSelectionOverlayProxy()
        }
    }

    func toggleRefinementOverlay() {
        selectionRefinementDraft?.showsOverlay.toggle()
        syncSelectionOverlayProxy()
    }

    func cancelSelectionRefinementPreview() {
        guard selectionRefinementDraft != nil else { return }
        selectionPreviewRequest = UUID()
        selectionPreviewCoordinator.cancel()
        selectionRefinementDraft = nil
        syncSelectionOverlayProxy()
    }

    func applySelectionRefinementPreview() {
        guard let draft = selectionRefinementDraft, !draft.isComputing, draft.error == nil,
              draft.generation == documentRenderGeneration,
              workspace.selection.committedShape == draft.source else { return }
        if draft.preview == draft.source { cancelSelectionRefinementPreview(); return }
        guard checkpointSelectionChangeIfPossible(previousCommittedShape: draft.source) else { return }
        bootstrap.workspaceStore.updateSelection { selection in
            selection = .empty
            selection.committedShape = draft.preview
        }
        cancelSelectionRefinementPreview()
        refreshLightweight()
        showStatus(.init(kind: .success, message: "已\(draft.kind.title)选区 \(draft.radius) px"))
    }
}
