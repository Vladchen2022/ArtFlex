import AppKit

extension WorkspaceViewModel {
    func handleKeyDown(_ event: NSEvent) -> Bool {
        guard !Self.isEditingTextInKeyWindow else { return false }
        if isPreparingDocumentEdit {
            if event.keyCode == 53 { cancelDocumentPreparation() }
            return true
        }
        if selectionRefinementDraft != nil || textureAdjustmentSettings != nil {
            if event.keyCode == 53 {
                cancelSelectionRefinementPreview()
                finishRecentTextureAdjustment(apply: false)
                return true
            }
            if event.keyCode == 36 {
                if selectionRefinementDraft != nil { applySelectionRefinementPreview() }
                else { finishRecentTextureAdjustment(apply: true) }
                return true
            }
            return true
        }

        if event.keyCode == 53, isHistoryNavigating {
            if historyNavigator.isPreviewing { cancelVisibleHistoryPreview() }
            else {
                historyNavigator.cancelPendingHistoryNavigation()
                showStatus(.init(kind: .info, message: "已取消历史准备，保留当前画布"))
            }
            return true
        }
        guard !MenuKeyboardOwnership.shared.isTracking else { return false }
        let normalizedModifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.keyCode == 53, isBucketFillInProgress {
            cancelBucketFill()
            return true
        }

        // The momentary HUD must stay on the shortest possible event path. In particular,
        // do not make it wait behind tool/session-specific keyboard dispatch.
        if shortcutSettings.quickColorPickerShortcut.matchesKeyDown(event) {
            armQuickColorPickerShortcutIfNeeded()
            return true
        }

        if toggleSmartSelectionDisplayModeIfPossible(event) {
            return true
        }

        if applySmartSelectionThresholdShortcut(event) {
            return true
        }

        if workspace.toolSession.activeTool == .perspective,
           normalizedModifiers.isEmpty {
            if event.keyCode == 51 || event.keyCode == 117 {
                guard selectedPerspectiveAnchorID != nil else { return false }
                deleteSelectedPerspectiveGuideAnchor()
                return true
            }
            if event.keyCode == 53 {
                if perspectiveGuideMatchState.isActive {
                    stopPerspectiveGuideMatch()
                    return true
                }
                selectedPerspectiveAnchorID = nil
                endPerspectiveGuideInteraction()
                return true
            }
        }

        if workspace.toolSession.activeTool == .blockReference,
           handleBlockReferenceKeyDown(event) {
            return true
        }

        if workspace.toolSession.activeTool == .canvasCrop {
            if event.keyCode == 36 || event.keyCode == 76 {
                applyCanvasCrop()
                return true
            }
            if event.keyCode == 53 {
                cancelCanvasCrop()
                return true
            }
        }

        if workspace.toolSession.activeTool == .brightnessAdjust {
            switch brightnessAdjustmentEditorMode {
            case .colorParameters:
                if handleColorAdjustmentKeyDown(event, modifiers: normalizedModifiers) {
                    return true
                }
            case .curves:
                if handleCurveAdjustmentKeyDown(event, modifiers: normalizedModifiers) {
                    return true
                }
            }
        } else if handleCurveAdjustmentKeyDown(event, modifiers: normalizedModifiers) {
            return true
        }

        if !isSimplePainting, normalizedModifiers.isEmpty,
           event.charactersIgnoringModifiers?.lowercased() == "a" {
            toggleLayerTransparentPixelLock(workspace.document.activeLayerID)
            return true
        }

        if handleOilPaintShortcut(event) {
            return true
        }

        if event.keyCode == 53, patternPlacementPhase != .idle {
            cancelPatternPlacement(keepSelection: true)
            return true
        }

        if (event.keyCode == 36 || event.keyCode == 76),
           workspace.toolSession.activeTool == .straightLine,
           straightLineState.phase == .pending {
            return commitPendingStraightLine()
        }

        if event.keyCode == 53,
           workspace.toolSession.activeTool == .straightLine,
           straightLineState.phase != .idle {
            cancelStraightLineInteraction()
            return true
        }

        if event.keyCode == 53,
           workspace.toolSession.activeTool == .linearGradient,
           linearGradientState.phase != .idle {
            cancelLinearGradientInteraction()
            return true
        }

        if (event.keyCode == 36 || event.keyCode == 76),
           workspace.toolSession.activeTool == .linearGradient,
           linearGradientState.isActiveSession {
            applyActiveGradientSession()
            return true
        }

        if event.keyCode == 53,
           workspace.toolSession.activeTool == .sectorGradient,
           sectorGradientState.phase != .idle {
            cancelSectorGradientInteraction()
            return true
        }

        if (event.keyCode == 36 || event.keyCode == 76),
           workspace.toolSession.activeTool == .sectorGradient,
           sectorGradientState.isActiveSession {
            applyActiveGradientSession()
            return true
        }

        if event.keyCode == 53,
           workspace.toolSession.activeTool == .polygonSelection,
           polygonSelectionState.phase != .idle {
            cancelPolygonSelectionInteraction()
            return true
        }

        if (event.keyCode == 51 || event.keyCode == 117),
           workspace.toolSession.activeTool == .polygonSelection,
           polygonSelectionState.phase == .building {
            undoLastPolygonSelectionPoint()
            return true
        }

        if workspace.toolSession.activeTool == .freeTransform {
            if event.keyCode == 36 || event.keyCode == 76 { // Enter
                applySelectionTransform()
                return true
            }
            if event.keyCode == 53 { // ESC
                cancelSelectionTransform()
                return true
            }
        }

        if isTransformingSelection && workspace.toolSession.activeTool != .freeTransform {
            if event.keyCode == 36 || event.keyCode == 76 { // Enter
                applySelectionTransform()
                return true
            }
            if event.keyCode == 53 { // ESC
                cancelSelectionTransform()
                return true
            }
        }

        if isBrushTipCanvasFocused,
           normalizedModifiers.intersection([.command, .control]).isEmpty == false,
           event.charactersIgnoringModifiers?.lowercased() == "v" {
            return importBrushTipImage(fromPasteboard: .general)
        }

        if isColorBlocksPanelFocused,
           workspace.colorPanel.mode == .blocks,
           normalizedModifiers.intersection([.command, .control]).isEmpty == false,
           event.charactersIgnoringModifiers?.lowercased() == "v" {
            return importColorPanelPalette(fromPasteboard: .general)
        }

        if normalizedModifiers == [.command, .option, .shift],
           event.charactersIgnoringModifiers?.lowercased() == "e" {
            stampVisibleLayers()
            return true
        }

        if !isSimplePainting, normalizedModifiers == [.command, .shift],
           event.charactersIgnoringModifiers?.lowercased() == "c" {
            copyMergedPixels()
            return true
        }

        if normalizedModifiers == [.command],
           let shortcut = event.charactersIgnoringModifiers?.lowercased() {
            switch shortcut {
            case "c":
                copyPixels()
                return true
            case "x":
                cutPixels()
                return true
            case "v":
                pastePixels()
                return true
            default:
                break
            }
        }

        if isSimplePainting, normalizedModifiers.intersection([.command, .control, .option, .shift]).isEmpty,
           let digit = event.charactersIgnoringModifiers, digit.count == 1, let shortcut = Int(digit) {
            return activateBrushPresetShortcut(slotIndex: shortcut == 0 ? 9 : shortcut - 1)
        }

        if normalizedModifiers.intersection([.command, .control, .option]).isEmpty,
           let digit = event.charactersIgnoringModifiers,
           let shortcut = Int(digit),
           (1...4).contains(shortcut),
           activateBrushPresetShortcut(slotIndex: shortcut - 1) {
            return true
        }

        if event.keyCode == 49 {
            if !isPanModeActive {
                setPanModeActive(true)
            }
            return true
        }

        if event.keyCode == 53 {
            guard workspace.selection.displayRect != nil else { return false }
            clearSelection()
            return true
        }

        if !isSimplePainting, isForegroundColorFillShortcut(
            keyCode: event.keyCode,
            modifiers: normalizedModifiers
        ) {
            fillLegalPixelsWithForegroundColorShortcut()
            return true
        }

        if (event.keyCode == 51 || event.keyCode == 117),
           normalizedModifiers.isEmpty {
            deleteSelectionOrActiveLayer()
            return true
        }

        if normalizedModifiers.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "d" {
            guard workspace.selection.displayRect != nil else { return true }
            clearSelection()
            return true
        }

        if momentaryTools.keyDown(event) { return true }
        if let shortcutKey = event.charactersIgnoringModifiers?.uppercased(),
           handleToolShortcutKey(shortcutKey, modifiers: normalizedModifiers) {
            return true
        }

        if let direction = brushSizeShortcutDirection(for: event) {
            if isBrushTipCanvasFocused {
                adjustBrushTipEditorBrushSize(by: direction)
            } else {
                adjustBrushSize(by: direction)
            }
            return true
        }

        return false
    }

    private func handleOilPaintShortcut(_ event: NSEvent) -> Bool {
        let isBrushContext = workspace.toolSession.activeTool == .brush
            || (workspace.toolSession.activeTool == .eyedropper && previousToolBeforeEyedropper == .brush)
        guard isBrushContext,
              workspace.toolSession.brush.oilPaint.isEnabled,
              workspace.toolSession.brush.effectivePaintJitterAmount > 0.001 else {
            return false
        }
        if shortcutSettings.oilPaintWashShortcut.matchesKeyDown(event) {
            washOilPaintBrush()
            return true
        }
        if shortcutSettings.oilPaintLoadShortcut.matchesKeyDown(event) {
            loadSelectedColorIntoOilPaintBrush()
            return true
        }
        return false
    }

    func handleKeyUp(_ event: NSEvent) -> Bool {
        if momentaryTools.keyUp(event) { return true }
        if shortcutSettings.quickColorPickerShortcut.matchesKeyUp(event),
           isQuickColorPickerShortcutActive {
            cancelQuickColorPickerShortcut()
            return true
        }

        guard event.keyCode == 49 else { return false }
        if isPanModeActive {
            setPanModeActive(false)
        }
        return true
    }

    func handleModifierFlagsChanged(_ modifierFlags: NSEvent.ModifierFlags) -> Bool {
        let normalizedModifiers = modifierFlags.intersection(.deviceIndependentFlagsMask)
        if isQuickColorPickerShortcutActive,
           !shortcutSettings.quickColorPickerShortcut.modifiersStillSatisfied(by: normalizedModifiers) {
            cancelQuickColorPickerShortcut()
        }
        return false
    }
}
