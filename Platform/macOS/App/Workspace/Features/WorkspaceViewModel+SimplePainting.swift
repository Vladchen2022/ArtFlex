import ArtFlexPolicies
import ArtFlexLifecycle
import AppKit

extension WorkspaceViewModel {
    var isSimplePainting: Bool { simplePaintingProfile != nil }

    func simplePaintingAllows(_ tool: ToolKind) -> Bool {
        simplePaintingProfile?.allows(tool) ?? true
    }

    var canAddSimplePaintingLayer: Bool {
        simplePaintingProfile?.layerAdditionIssue(currentCount: workspace.document.paintLayers.count, adding: 1) == nil
    }

    var workspaceForNewDocumentSession: WorkspaceState {
        var state = workspace
        if let regularPaintingTools {
            var tools = regularPaintingTools.session
            tools.selectedColor = state.toolSession.selectedColor
            state.toolSession = tools
        }
        return state
    }

    func enterSimplePainting(_ profile: SimplePaintingProfile) -> Bool {
        if let issue = profile.configurationIssue(in: workspace.brushLibrary) ?? profile.documentIssue(workspace.document) {
            showStatus(.init(kind: .info, message: issue))
            return false
        }
        guard prepareSimplePaintingTransition(), let firstBrushID = profile.brushIDs.first else { return false }
        let brushes = profile.resolvedBrushes(in: workspace.brushLibrary)
        let saved = simplePaintingProfile?.id == profile.id
            ? (session: workspace.toolSession, brushID: simpleBrushPresetID)
            : simplePaintingToolsByProfile[profile.id]
        let presetID = saved?.brushID.flatMap { profile.brushIDs.contains($0) ? $0 : nil } ?? firstBrushID
        guard let preset = brushes.first(where: { $0.id == presetID }) else { return false }
        momentaryTools.restore()
        if isSimplePainting { restoreRegularPaintingTools() }
        regularPaintingTools = .init(session: workspace.toolSession, groups: toolGroupSurfaceTools,
            canvasLocked: isCanvasViewportLocked, luminosityPreview: isLuminosityPreviewEnabled, proofProfile: colorProofProfile)
        let previous = workspace.toolSession
        cancelQuickColorPickerShortcut()
        closeReferenceImageFloatingPanel()
        isColorBlocksPanelFocused = false
        isBrushTipCanvasFocused = false
        isPanModeActive = false
        isWorkspaceChromeHidden = false
        setCanvasViewportLocked(false)
        isLuminosityPreviewEnabled = false
        colorProofProfile = nil
        performToolSelection(.brush, updatesReferenceEditing: false)
        var brush = preset.brush
        if let saved, saved.brushID == presetID {
            let previousBrush = saved.session.drawingBrush
            brush.size = previousBrush.size
            brush.opacity = previousBrush.opacity
            brush.paintJitterAmount = previousBrush.paintJitterAmount
            brush.compoundBrush.globalPaintJitterAmount = previousBrush.compoundBrush.globalPaintJitterAmount
            brush.oilPaint = previousBrush.oilPaint
        }
        bootstrap.workspaceStore.updateToolSession { session in
            session.smudgeBrush = saved?.session.effectiveSmudgeBrush ?? previous.effectiveSmudgeBrush
            session.smudgeBrushUsesIndependentSettings = true
            session.eraserBrush = saved?.session.eraserBrush ?? previous.eraserBrush
            session.brush = brush
            session.oilPaintOutputMode = saved?.session.oilPaintOutputMode ?? .reservoir
            session.washOilPaintReservoir()
        }
        simplePaintingBrushes = brushes
        simplePaintingProfile = profile
        simpleBrushPresetID = presetID
        refreshToolSessionOnly()
        showStatus(.init(kind: .info, message: "已进入简易模式：\(profile.name)"))
        return true
    }

    @discardableResult
    func exitSimplePainting() -> Bool {
        guard isSimplePainting else { return true }
        guard prepareSimplePaintingTransition() else { return false }
        restoreRegularPaintingTools()
        showStatus(.init(kind: .info, message: "已退出简易模式"))
        return true
    }

    private func prepareSimplePaintingTransition() -> Bool {
        guard !momentaryTools.pointerIsDown,
              !isWorkflowAdjustmentActive, editingSessions.persistenceActivity.isEmpty,
              !isProjectSaving, !isProjectOpening, !isHistoryNavigating, !historyNavigator.isPreviewing,
              snapshotCompareSession == nil, ideationSession == nil,
              patternPlacementPhase == .idle, straightLineState.phase == .idle, !hasPendingBrushTipDraft,
              finishBrushWorkBeforePixelEdit(reason: "simplePainting.transition") else {
            showStatus(.init(kind: .info, message: "请先完成或取消当前编辑，再切换绘画模式"))
            return false
        }
        return true
    }

    func restoreRegularPaintingTools() {
        guard let profile = simplePaintingProfile, let regular = regularPaintingTools else { return }
        momentaryTools.restore()
        momentaryTools.discard()
        simplePaintingToolsByProfile[profile.id] = (workspace.toolSession, simpleBrushPresetID)
        cancelQuickColorPickerShortcut()
        let selectedColor = workspace.toolSession.selectedColor
        simplePaintingProfile = nil
        simpleBrushPresetID = nil
        simplePaintingBrushes = []
        regularPaintingTools = nil
        var restored = regular.session
        if restored.selectedColor != selectedColor {
            restored.selectedColor = selectedColor
            restored.washOilPaintReservoir()
        }
        performToolSelection(restored.activeTool, updatesReferenceEditing: false)
        bootstrap.workspaceStore.updateToolSession { $0 = restored }
        toolGroupSurfaceTools = regular.groups
        setCanvasViewportLocked(regular.canvasLocked)
        isLuminosityPreviewEnabled = regular.luminosityPreview
        colorProofProfile = regular.proofProfile
        refreshToolSessionOnly()
    }

    func selectSimplePaintingBrush(_ preset: BrushPreset) {
        guard simplePaintingProfile?.brushIDs.contains(preset.id) == true,
              simplePaintingBrushes.contains(preset),
              !momentaryTools.pointerIsDown, !isTransformingSelection, !isApplyingTransformCommit,
              canvasCropState.bounds == nil,
              finishBrushWorkBeforePixelEdit(reason: "simplePainting.selectBrush") else { return }
        if workspace.toolSession.activeTool != .brush { selectTool(.brush) }
        guard workspace.toolSession.activeTool == .brush else { return }
        if simpleBrushPresetID != preset.id {
            bootstrap.workspaceStore.updateToolSession {
                $0.brush = preset.brush
                $0.washOilPaintReservoir()
            }
            simpleBrushPresetID = preset.id
            refreshToolSessionOnly()
        }
        showStatus(.init(kind: .info, message: "已选择\(preset.name)"))
    }

    func permitsSimplePaintingHistoryStep(_ direction: VisibleHistoryNavigationDirection) -> Bool {
        guard let profile = simplePaintingProfile,
              let document = bootstrap.historyController.nextDocument(in: direction),
              profile.documentIssue(document) != nil else { return true }
        simpleHistoryExitRequest = direction
        return false
    }

    func exitSimplePaintingAndApplyHistory(_ direction: VisibleHistoryNavigationDirection) {
        simpleHistoryExitRequest = nil
        guard exitSimplePainting() else { return }
        if direction == .undo { undo() } else { redo() }
    }
}
