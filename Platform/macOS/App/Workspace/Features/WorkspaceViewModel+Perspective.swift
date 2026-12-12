import AppKit

extension WorkspaceViewModel {
    var perspectiveGuide: PerspectiveGuideState? {
        workspace.document.perspectiveGuide
    }

    func activatePerspectiveGuideForEditing() {
        selectedPerspectiveAnchorID = nil
        perspectiveGuideInteractionTarget = nil
        perspectiveGuideInteractionLastPoint = nil
        perspectiveGuideInteractionHasCheckpoint = false

        if bootstrap.workspaceStore.state.document.perspectiveGuide == nil {
            createPerspectiveGuide()
            return
        }

        var didChange = false
        bootstrap.workspaceStore.updateDocument { document in
            guard var guide = document.perspectiveGuide else { return }
            if !guide.isVisible {
                guide.isVisible = true
                didChange = true
            }
            if guide.isLocked {
                guide.isLocked = false
                didChange = true
            }
            document.perspectiveGuide = guide
        }
        if didChange {
            notePerspectiveGuideChanged()
        }
    }

    func createPerspectiveGuide() {
        guard perspectiveGuide == nil else { return }
        guard capturePerspectiveGuideCheckpoint(operationKind: "perspective.create") else { return }
        let canvasSize = bootstrap.workspaceStore.state.document.canvasSize
        bootstrap.workspaceStore.updateDocument { document in
            document.perspectiveGuide = .initial(canvasSize: canvasSize)
        }
        selectedPerspectiveAnchorID = nil
        notePerspectiveGuideChanged()
    }

    func lockPerspectiveGuideForPainting() {
        perspectiveGuideMatchState.isActive = false
        perspectiveGuideMatchState.draftLine = nil
        selectedPerspectiveAnchorID = nil
        perspectiveGuideInteractionTarget = nil
        perspectiveGuideInteractionLastPoint = nil
        perspectiveGuideInteractionHasCheckpoint = false
        isAdjustingPerspectiveGuideStyle = false

        var didChange = false
        bootstrap.workspaceStore.updateDocument { document in
            guard var guide = document.perspectiveGuide, !guide.isLocked else { return }
            guide.isLocked = true
            document.perspectiveGuide = guide
            didChange = true
        }
        if didChange {
            notePerspectiveGuideChanged()
        }
    }

    func setPerspectiveGuideMode(_ mode: PerspectiveGuideMode) {
        guard var guide = perspectiveGuide, guide.mode != mode else { return }
        guard capturePerspectiveGuideCheckpoint(operationKind: "perspective.mode") else { return }
        guide.setMode(mode, canvasSize: workspace.document.canvasSize)
        replacePerspectiveGuide(guide)
    }

    func setPerspectiveVerticalDirection(_ direction: PerspectiveVerticalDirection) {
        guard var guide = perspectiveGuide, guide.verticalDirection != direction else { return }
        guard capturePerspectiveGuideCheckpoint(operationKind: "perspective.verticalDirection") else { return }
        guide.setVerticalDirection(direction, canvasSize: workspace.document.canvasSize)
        replacePerspectiveGuide(guide)
    }

    func setPerspectiveGuideVisibility(_ isVisible: Bool) {
        guard var guide = perspectiveGuide, guide.isVisible != isVisible else { return }
        guard capturePerspectiveGuideCheckpoint(operationKind: "perspective.visibility") else { return }
        guide.isVisible = isVisible
        replacePerspectiveGuide(guide)
    }

    func setPerspectiveGuideLocked(_ isLocked: Bool) {
        guard var guide = perspectiveGuide, guide.isLocked != isLocked else { return }
        guard capturePerspectiveGuideCheckpoint(operationKind: "perspective.lock") else { return }
        guide.isLocked = isLocked
        replacePerspectiveGuide(guide)
        if isLocked {
            perspectiveGuideInteractionTarget = nil
            perspectiveGuideInteractionLastPoint = nil
            perspectiveGuideInteractionHasCheckpoint = false
        }
    }

    func setPerspectiveGuideStyleEditing(_ isEditing: Bool) {
        if isEditing {
            guard !isAdjustingPerspectiveGuideStyle else { return }
            isAdjustingPerspectiveGuideStyle = capturePerspectiveGuideCheckpoint(
                operationKind: "perspective.style"
            )
        } else {
            isAdjustingPerspectiveGuideStyle = false
        }
    }

    func setPerspectiveGuideOpacity(_ opacity: Float) {
        guard var guide = perspectiveGuide else { return }
        let resolved = min(max(opacity, 0.05), 1)
        guard abs(guide.opacity - resolved) > 0.0001 else { return }
        guide.opacity = resolved
        replacePerspectiveGuide(guide)
    }

    func setPerspectiveGuideLineWidth(_ lineWidth: Float) {
        guard var guide = perspectiveGuide else { return }
        let resolved = min(max(lineWidth, 0.5), 4)
        guard abs(guide.lineWidth - resolved) > 0.0001 else { return }
        guide.lineWidth = resolved
        replacePerspectiveGuide(guide)
    }

    func setPerspectiveGuideColor(_ color: RGBAColor) {
        guard var guide = perspectiveGuide, guide.color != color else { return }
        guard capturePerspectiveGuideCheckpoint(operationKind: "perspective.color") else { return }
        guide.color = color.withAlpha(1)
        guide.normalizeStyle()
        replacePerspectiveGuide(guide)
    }

    func resetPerspectiveGuide() {
        guard perspectiveGuide != nil else { return }
        guard capturePerspectiveGuideCheckpoint(operationKind: "perspective.reset") else { return }
        replacePerspectiveGuide(.initial(canvasSize: workspace.document.canvasSize))
        selectedPerspectiveAnchorID = nil
    }

    func clearPerspectiveGuide() {
        guard perspectiveGuide != nil else { return }
        guard capturePerspectiveGuideCheckpoint(operationKind: "perspective.clear") else { return }
        selectedPerspectiveAnchorID = nil
        perspectiveGuideInteractionTarget = nil
        perspectiveGuideInteractionLastPoint = nil
        perspectiveGuideInteractionHasCheckpoint = false
        isAdjustingPerspectiveGuideStyle = false
        bootstrap.workspaceStore.updateDocument { document in
            document.perspectiveGuide = nil
        }
        notePerspectiveGuideChanged()
    }

    func deleteSelectedPerspectiveGuideAnchor() {
        guard let selectedPerspectiveAnchorID,
              var guide = perspectiveGuide,
              guide.anchors.contains(where: { $0.id == selectedPerspectiveAnchorID }) else { return }
        guard capturePerspectiveGuideCheckpoint(operationKind: "perspective.deleteAnchor") else { return }
        guide.anchors.removeAll { $0.id == selectedPerspectiveAnchorID }
        self.selectedPerspectiveAnchorID = nil
        replacePerspectiveGuide(guide)
    }

    func setSelectedPerspectiveAnchorConnection(
        _ isEnabled: Bool,
        role: PerspectiveVanishingPointRole
    ) {
        guard let selectedPerspectiveAnchorID,
              var guide = perspectiveGuide,
              let index = guide.anchors.firstIndex(where: { $0.id == selectedPerspectiveAnchorID }),
              guide.anchors[index].connects(to: role) != isEnabled else { return }
        guard capturePerspectiveGuideCheckpoint(operationKind: "perspective.anchorConnection") else { return }
        guide.anchors[index].setConnection(isEnabled, to: role)
        replacePerspectiveGuide(guide)
    }

    func beginPerspectiveGuideInteraction(at point: CanvasPoint, hitRadius: Double) {
        guard workspace.toolSession.activeTool == .perspective,
              var guide = perspectiveGuide,
              guide.isVisible,
              !guide.isLocked else { return }

        perspectiveGuideInteractionHasCheckpoint = false
        perspectiveGuideInteractionLastPoint = point

        if let target = perspectiveGuideHitTarget(
            state: guide,
            point: point,
            hitRadius: hitRadius,
            canvasSize: workspace.document.canvasSize
        ) {
            perspectiveGuideInteractionTarget = target
            if case .anchor(let anchorID) = target {
                selectedPerspectiveAnchorID = anchorID
            } else {
                selectedPerspectiveAnchorID = nil
            }
            return
        }

        guard point.x >= 0,
              point.y >= 0,
              point.x <= Double(workspace.document.canvasSize.width),
              point.y <= Double(workspace.document.canvasSize.height),
              capturePerspectiveGuideCheckpoint(operationKind: "perspective.addAnchor") else {
            perspectiveGuideInteractionTarget = nil
            perspectiveGuideInteractionLastPoint = nil
            return
        }

        let anchor = guide.makeAnchor(at: point)
        guide.anchors.append(anchor)
        perspectiveGuideInteractionTarget = .anchor(anchor.id)
        selectedPerspectiveAnchorID = anchor.id
        perspectiveGuideInteractionHasCheckpoint = true
        replacePerspectiveGuide(guide)
    }

    func updatePerspectiveGuideInteraction(to point: CanvasPoint) {
        guard let target = perspectiveGuideInteractionTarget,
              let lastPoint = perspectiveGuideInteractionLastPoint,
              var guide = perspectiveGuide else { return }
        let delta = CanvasPoint(x: point.x - lastPoint.x, y: point.y - lastPoint.y)
        guard abs(delta.x) > 0.0001 || abs(delta.y) > 0.0001 else { return }

        if !perspectiveGuideInteractionHasCheckpoint {
            guard capturePerspectiveGuideCheckpoint(operationKind: "perspective.moveControl") else { return }
            perspectiveGuideInteractionHasCheckpoint = true
        }

        switch target {
        case .vanishingPoint(let role):
            let current = guide.vanishingPoint(for: role)
            guide.setVanishingPoint(
                CanvasPoint(x: current.x + delta.x, y: current.y + delta.y),
                for: role
            )
        case .horizon:
            guide.leftVanishingPoint = CanvasPoint(
                x: guide.leftVanishingPoint.x + delta.x,
                y: guide.leftVanishingPoint.y + delta.y
            )
            if guide.mode != .onePoint {
                guide.rightVanishingPoint = CanvasPoint(
                    x: guide.rightVanishingPoint.x + delta.x,
                    y: guide.rightVanishingPoint.y + delta.y
                )
            }
        case .anchor(let anchorID):
            guard let index = guide.anchors.firstIndex(where: { $0.id == anchorID }) else { return }
            let current = guide.anchors[index].position
            guide.anchors[index].position = CanvasPoint(
                x: current.x + delta.x,
                y: current.y + delta.y
            )
        }

        perspectiveGuideInteractionLastPoint = point
        replacePerspectiveGuide(guide)
    }

    func endPerspectiveGuideInteraction() {
        perspectiveGuideInteractionTarget = nil
        perspectiveGuideInteractionLastPoint = nil
        perspectiveGuideInteractionHasCheckpoint = false
    }

    private func capturePerspectiveGuideCheckpoint(operationKind: String) -> Bool {
        checkpointHistoryIfPossible(
            operationKind: operationKind,
            captureMode: .workspaceOnly
        )
    }

    private func replacePerspectiveGuide(_ guide: PerspectiveGuideState) {
        var normalized = guide
        normalized.normalizeStyle()
        bootstrap.workspaceStore.updateDocument { document in
            document.perspectiveGuide = normalized
        }
        notePerspectiveGuideChanged()
    }

    /// Shared document bridge used by the 3D block-reference subsystem. Keeping
    /// the store mutation here avoids coupling block geometry code to AppBootstrap.
    func replacePerspectiveGuideFromBlockReference(_ guide: PerspectiveGuideState) {
        guard capturePerspectiveGuideCheckpoint(operationKind: "perspective.fromBlockCamera") else { return }
        replacePerspectiveGuide(guide)
    }

    @discardableResult
    func replacePerspectiveGuideFromMatch(_ guide: PerspectiveGuideState) -> Bool {
        guard capturePerspectiveGuideCheckpoint(operationKind: "perspective.match") else { return false }
        selectedPerspectiveAnchorID = nil
        replacePerspectiveGuide(guide)
        return true
    }

    private func notePerspectiveGuideChanged() {
        hasUnsavedChanges = true
        refreshPerspectiveGuideOnly()
    }

    @discardableResult
    func captureBlockReferenceHistoryCheckpoint(operationKind: String) -> Bool {
        checkpointHistoryIfPossible(
            operationKind: operationKind,
            captureMode: .workspaceOnly
        )
    }

    @discardableResult
    func updateBlockReferenceDocument(
        operationKind: String? = nil,
        normalizesScene: Bool = true,
        _ transform: (inout BlockReferenceScene?) -> Void
    ) -> Bool {
        if blockReferenceWorkflow.interactionPreview != nil, operationKind == nil {
            transform(&blockReferenceWorkflow.interactionPreview)
            if normalizesScene { blockReferenceWorkflow.interactionPreview?.normalize() }
            return true
        }
        var candidate = workspace.document.blockReferenceScene
            ?? (workspace.toolSession.activeTool == .blockReference ? .empty : nil)
        transform(&candidate)
        if normalizesScene { candidate?.normalize() }
        guard candidate != workspace.document.blockReferenceScene else { return true }
        if let operationKind,
           !captureBlockReferenceHistoryCheckpoint(operationKind: operationKind) {
            return false
        }
        bootstrap.workspaceStore.updateDocument { document in
            document.blockReferenceScene = candidate
        }
        hasUnsavedChanges = true
        refreshDocumentOverlayOnly()
        return true
    }

    /// Updates the global reusable module library without marking the current drawing dirty.
    func updateBlockReferenceModuleLibrary(
        _ transform: (inout BlockReferenceModuleLibraryState) -> Void
    ) {
        bootstrap.workspaceStore.updateBlockReferenceModuleLibrary { library in
            transform(&library)
            library.normalize()
        }
        persistBlockReferenceModuleLibrary()
        refreshLightweight(reason: "block-reference-module-library")
    }
}
