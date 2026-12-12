import AppKit
import os
@preconcurrency import Metal

extension WorkspaceViewModel {
    func selectTool(_ tool: ToolKind) {
        guard simplePaintingAllows(tool) else { return }
        if !momentaryTools.isSelecting { momentaryTools.discard() }
        guard editableLayerDraft == nil else { return }
        if isPreparingDocumentEdit { cancelDocumentPreparation() }
        cancelSelectionRefinementPreview()
        finishRecentTextureAdjustment(apply: false)
        paintingBlocker = nil
        ideationBranchActivityHandler?()
        let normalizedTool = Self.normalizedAvailableTool(tool)
        let currentTool = workspace.toolSession.activeTool
        let shouldRevealBrushLibrary = normalizedTool == .brush
        if isApplyingGradientCommit, normalizedTool != currentTool {
            deferredGradientAction = .toolSwitch(normalizedTool)
            return
        }
        if currentTool != normalizedTool, bootstrap.strokeEngine.hasOpenStroke || maskStrokeHistoryAccepted {
            showStatus(.init(kind: .info, message: "请先抬笔，再切换工具"))
            return
        }
        if currentTool == normalizedTool {
            if isGeneratorStrokeModeEnabled {
                exitGeneratorMode(showFeedback: false)
                if shouldRevealBrushLibrary {
                    revealBrushLibraryPanel()
                }
                showToolSelectionStatus(for: normalizedTool)
                return
            }
            if patternPlacementPhase != .idle {
                cancelPatternPlacement(keepSelection: true)
            }
            if shouldRevealBrushLibrary {
                revealBrushLibraryPanel()
            }
            return
        }
        if deferSwitchUntilTransformApplies(.tool(normalizedTool)) { return }
        if currentTool == .straightLine, straightLineState.phase == .pending {
            guard commitPendingStraightLine() else { return }
        } else if currentTool == .straightLine, straightLineState.phase != .idle {
            cancelStraightLineInteraction()
        }
        if currentTool != normalizedTool
            && !resolveColorAdjustmentSessionIfNeeded(reason: .toolChange) {
            return
        }
        if currentTool != normalizedTool
            && !resolveCurveAdjustmentSessionIfNeeded(reason: .toolChange) {
            return
        }
        if patternPlacementPhase != .idle {
            cancelPatternPlacement(keepSelection: true)
        }
        if shouldAutoApplyGradientBeforeSelectingTool(normalizedTool) {
            deferredGradientAction = .toolSwitch(normalizedTool)
            transformLogger.debug("[gradient] autoApplyOnToolSwitch=true sessionState=\(self.gradientSessionStateDescription(), privacy: .public)")
            transformLogger.debug("[gradient] deferredToolSwitch=true sessionTool=\(String(describing: self.activeGradientTool()), privacy: .public)")
            guard !isApplyingGradientCommit else { return }
            applyActiveGradientSession()
            return
        }
        if (currentTool == .brush && normalizedTool != .brush)
            || (currentTool != .brush && isBrushLikeTool(currentTool) && !isBrushLikeTool(normalizedTool)) {
            guard flushBrushEditingBoundary(reason: "Tools.change") else { return }
        }
        if currentTool == .textureFill, normalizedTool != .textureFill {
            resetTextureFillGesture(reason: "toolChange")
        }
        if currentTool == .canvasCrop, normalizedTool != .canvasCrop {
            canvasCropState.cancel()
        }
        if gradientSession.hasDraft { gradientSession.cancel() }
        performToolSelection(normalizedTool)
        if shouldRevealBrushLibrary {
            revealBrushLibraryPanel()
        }
    }

    func selectToolFromUI(_ tool: ToolKind, shortcutLabel: String? = nil) {
        let previousTool = workspace.toolSession.activeTool
        let requestedTool = Self.normalizedAvailableTool(tool)
        selectTool(requestedTool)
        let selectedTool = workspace.toolSession.activeTool
        if selectedTool == requestedTool,
           selectedTool != previousTool || shortcutLabel != nil {
            showToolSelectionStatus(for: requestedTool, shortcutLabel: shortcutLabel)
        }
    }

    func prepareMomentaryTool(_ tool: ToolKind, keyCode: UInt16, timestamp: TimeInterval) -> MomentaryToolState? {
        guard simplePaintingAllows(tool), isSessionActive, !hasModalEditSession, !isWorkflowAdjustmentActive,
              patternPlacementPhase == .idle, !isApplyingGradientCommit,
              !isTransformingSelection, straightLineState.phase == .idle,
              canvasCropState.bounds == nil,
              workspace.toolSession.activeTool != .blockReference,
              workspace.toolSession.activeTool != .brightnessAdjust,
              workspace.toolSession.activeTool != tool,
              flushBrushEditingBoundary(reason: "tool.temporary") else { return nil }
        return .init(keyCode: keyCode, startedAt: timestamp, tool: tool,
            originalTool: workspace.toolSession.activeTool,
            originalBrush: workspace.toolSession.brush, originalMaskLayerID: activeMaskEditingLayerID)
    }

    func restoreMomentaryTool(_ state: MomentaryToolState) {
        guard workspace.toolSession.activeTool == state.tool else { return }
        selectTool(state.originalTool)
        guard workspace.toolSession.activeTool == state.originalTool else { return }
        bootstrap.workspaceStore.updateToolSession { $0.brush = state.originalBrush }
        if let id = state.originalMaskLayerID, workspace.document.activeLayerID == id,
           workspace.document.layer(id)?.mask != nil { activeMaskEditingLayerID = id }
        refreshLightweight()
        showStatus(.init(kind: .info, message: "已返回\(state.originalTool.displayName)"))
    }

    private func showToolSelectionStatus(for tool: ToolKind, shortcutLabel: String? = nil) {
        let resolvedShortcutLabel = shortcutLabel
            ?? ToolSidebarGroup.group(containing: tool).map { shortcutSettings.shortcutDisplayTitle(for: $0) }
        showStatus(.init(
            kind: .info,
            message: "选择了\(tool.displayName)",
            shortcutLabel: resolvedShortcutLabel
        ))
    }

    private func nextSidebarGroupTool(_ group: ToolSidebarGroup) -> ToolKind {
        guard group.tools.count > 1 else {
            return displayedTool(for: group)
        }

        let current = displayedTool(for: group)
        let currentIndex = group.tools.firstIndex(of: current) ?? 0
        let nextIndex = (currentIndex + 1) % group.tools.count
        return group.tools[nextIndex]
    }

    func performToolSelection(_ tool: ToolKind, updatesReferenceEditing: Bool = true) {
        let tool = Self.normalizedAvailableTool(tool)
        let previousTool = workspace.toolSession.activeTool
        if tool == .eyedropper, previousTool != .eyedropper {
            previousToolBeforeEyedropper = previousTool
        } else if previousTool == .eyedropper, tool != .eyedropper {
            previousToolBeforeEyedropper = nil
        }
        if workspace.toolSession.activeTool != tool {
            resolveTransformSession(reason: .toolChange)
        }
        if tool != .brush, tool != .eraser {
            activeMaskEditingLayerID = nil
            lastLayerMaskStrokeSample = nil
            maskStrokeHistoryAccepted = false
        }
        if previousTool == .freeTransform, tool != .freeTransform, freeTransformUsesImplicitSelection {
            freeTransformUsesImplicitSelection = false
            implicitFreeTransformSelectionShape = nil
        }
        isGeneratorRegionSelectionArmed = false
        isGeneratorStrokeModeEnabled = false
        generatorStrokeSession = .init()
        editingSessions.lasso = LassoSamples()
        lassoSamplingDebugPoints = []
        samePathCommittedDebugShape = nil
        samePathPreviewDebugShape = nil
        straightLineState = .init()
        gradientSession.cancel()
        polygonSelectionState = .init()
        if tool == .canvasCrop {
            canvasCropState.cancel()
        }
        bootstrap.workspaceStore.updateToolSession { session in
            session.activeTool = tool
        }
        if updatesReferenceEditing {
            if previousTool == .perspective, tool != .perspective {
                lockPerspectiveGuideForPainting()
            } else if tool == .perspective {
                activatePerspectiveGuideForEditing()
            }
            if previousTool == .blockReference, tool != .blockReference {
                freezeBlockReferenceForPainting()
            } else if tool == .blockReference {
                activateBlockReferenceForEditing()
            }
        }
        syncBrightnessAdjustmentHotkeyState(for: tool)
        if let group = ToolSidebarGroup.group(containing: tool) {
            toolGroupSurfaceTools[group.id] = tool
        }
        if tool == .freeTransform {
            primeWholeLayerFreeTransformIdleStateIfNeeded(for: bootstrap.workspaceStore.state)
        } else {
            setFreeTransformPreview(.identity)
        }
        refreshLightweight()
    }

    func syncBrightnessAdjustmentHotkeyState(for activeTool: ToolKind? = nil) {
        let resolvedTool = activeTool ?? workspace.toolSession.activeTool
        colorAdjustmentAllowsIdleModeHotkeys =
            resolvedTool == .brightnessAdjust
            && brightnessAdjustmentEditorMode == .colorParameters
        curveAdjustmentAllowsIdleModeHotkeys =
            resolvedTool == .brightnessAdjust
            && brightnessAdjustmentEditorMode == .curves
    }

    private func revealBrushLibraryPanel() {
        brushLibraryRevealRequestID &+= 1
    }

    func presentNewCanvasSheet() {
        presentNewCanvasSheet(simpleProfile: simplePaintingProfile)
    }

    func presentNewCanvasSheet(simpleProfile: SimplePaintingProfile?) {
        guard !documentSession.isTransitionPending,
              canBeginDocumentPersistence(action: "新建画布") else { return }
        newCanvasSimpleProfile = simpleProfile ?? simplePaintingProfile
        isNewCanvasSheetPresented = true
    }

    func dismissNewCanvasSheet() {
        isNewCanvasSheetPresented = false
        newCanvasSimpleProfile = nil
    }

    var lassoFillMode: LassoFillMode {
        workspace.toolSession.activeTool == .textureFill ? .texture : .color
    }

    func setLassoFillMode(_ mode: LassoFillMode) {
        guard workspace.toolSession.activeTool == .lassoFill
                || workspace.toolSession.activeTool == .textureFill else { return }
        let tool: ToolKind = mode == .texture ? .textureFill : .lassoFill
        guard workspace.toolSession.activeTool != tool else { return }
        selectToolFromUI(tool)
    }

    func isSelected(group: ToolSidebarGroup) -> Bool {
        group.contains(workspace.toolSession.activeTool)
    }

    func activateSidebarGroup(_ group: ToolSidebarGroup) {
        selectToolFromUI(displayedTool(for: group))
    }

    func cycleSidebarGroup(_ group: ToolSidebarGroup) {
        guard group.isGrouped else {
            activateSidebarGroup(group)
            return
        }
        selectToolFromUI(nextSidebarGroupTool(group))
    }

    func handleToolShortcutKey(_ key: String, modifiers: NSEvent.ModifierFlags) -> Bool {
        let normalized = modifiers.intersection(.deviceIndependentFlagsMask)
        guard normalized.isDisjoint(with: [.command, .option, .control]) else { return false }
        guard let group = shortcutSettings.toolGroup(forShortcutKey: key) else { return false }
        let shortcutTitle = shortcutSettings.shortcutDisplayTitle(for: group)

        if let profile = simplePaintingProfile {
            if let tool = group.tools.first(where: profile.allows) {
                selectToolFromUI(tool, shortcutLabel: shortcutTitle)
            }
            return true
        }
        if normalized.contains(.shift), group.isGrouped {
            selectToolFromUI(nextSidebarGroupTool(group), shortcutLabel: "Shift+\(shortcutTitle)")
        } else {
            selectToolFromUI(displayedTool(for: group), shortcutLabel: shortcutTitle)
        }
        return true
    }

    func toggleWorkspaceChromeVisibility() {
        isWorkspaceChromeHidden.toggle()
    }
}
