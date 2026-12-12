import AppKit

extension WorkspaceViewModel {
    func setColorPanelMode(_ mode: ColorPanelMode) {
        imagePaletteExtractor.cancel()
        let selectedColor = workspace.toolSession.selectedColor
        bootstrap.workspaceStore.updateColorPanel { panel in
            panel.mode = mode
            if mode == .blocks, panel.basePaletteHSV == nil {
                panel.baseHSV = ColorBlocksEngine.rgbToHsv(selectedColor)
                panel.baseSource = .synced
                panel.baseName = ""
                panel.basePaletteHSV = ColorBlocksEngine.defaultBasePalette(baseHSV: panel.baseHSV)
            }
        }
        refreshLightweight()
    }

    func toggleColorPanelMode() {
        setColorPanelMode(workspace.colorPanel.mode == .picker ? .blocks : .picker)
    }

    func toggleGrayscaleMode() {
        setColorPanelMode(workspace.colorPanel.mode == .grayscale ? .picker : .grayscale)
    }

    func setGrayscaleBlockCount(_ count: Int) {
        bootstrap.workspaceStore.updateColorPanel { panel in
            panel.grayscaleBlockCount = count
        }
        refreshColorPanelOnly()
    }

    func selectGrayscaleBlock(at index: Int, count: Int) {
        guard count >= 2 else { return }
        let t = Float(index) / Float(count - 1)
        let value = 1.0 - t
        let color = RGBAColor(red: value, green: value, blue: value, alpha: 1)
        rememberReferenceImagePreviousColor(before: color)
        bootstrap.workspaceStore.updateToolSession { session in
            session.commitSelectedColor(color)
        }
        refreshColorPanelOnly(includeSelectedColor: true)
    }

    func syncColorPanelFromSelectedColor() {
        imagePaletteExtractor.cancel()
        let selectedColor = workspace.toolSession.selectedColor
        let baseHSV = ColorBlocksEngine.rgbToHsv(selectedColor)

        bootstrap.workspaceStore.updateColorPanel { panel in
            panel.baseHSV = baseHSV
            panel.baseSource = .synced
            panel.baseName = ""
            panel.basePaletteHSV = ColorBlocksEngine.defaultBasePalette(baseHSV: baseHSV)
            ColorBlocksEngine.syncPicker(to: selectedColor, state: &panel)
        }
        refreshLightweight()
        showStatus(.init(kind: .success, message: "已同步当前颜色"))
    }

    func refreshColorPanelBlocks() {
        imagePaletteExtractor.cancel()
        bootstrap.workspaceStore.updateColorPanel { panel in
            guard panel.baseSource != .image else { return }
            panel.basePaletteHSV = ColorBlocksEngine.makeRandomBasePalette(
                baseHSV: panel.baseHSV,
                state: panel
            )
        }
        refreshLightweight()
        showStatus(.init(kind: .success, message: "已刷新色块"))
    }

    func loadColorPanelPaletteFromImage() {
        guard !isChoosingPaletteImage else { return }
        isChoosingPaletteImage = true
        imagePaletteExtractor.cancel()
        let documentID = bootstrap.workspaceStore.state.document.metadata.drawingStatsID
        bootstrap.filePanelService.presentPaletteImageOpenPanel { [weak self] url in
            guard let self else { return }
            self.isChoosingPaletteImage = false
            guard self.bootstrap.workspaceStore.state.document.metadata.drawingStatsID == documentID,
                  let url else { return }
            self.importColorPanelPalette(from: url)
        }
    }

    @discardableResult
    func importColorPanelPalette(fromPasteboard pasteboard: NSPasteboard = .general) -> Bool {
        imagePaletteExtractor.start(from: pasteboard, completion: paletteImportCompletion())
    }

    @discardableResult
    func importColorPanelPalette(from url: URL) -> Bool {
        imagePaletteExtractor.start(from: .file(url), name: url.deletingPathExtension().lastPathComponent,
                                    completion: paletteImportCompletion())
        return true
    }

    @discardableResult
    func importColorPanelPalette(from providers: [NSItemProvider]) -> Bool {
        imagePaletteExtractor.start(from: providers, completion: paletteImportCompletion())
    }

    private func paletteImportCompletion() -> ImagePaletteExtractor.Completion {
        let documentID = bootstrap.workspaceStore.state.document.metadata.drawingStatsID
        return { [weak self] colors, name in
            guard let self,
                  self.bootstrap.workspaceStore.state.document.metadata.drawingStatsID == documentID else { return }
            self.applyImportedColorPanelPalette(colors, sourceName: name)
        }
    }

    @discardableResult
    private func applyImportedColorPanelPalette(_ colors: [RGBAColor], sourceName: String) -> Bool {
        let paletteHSV = ColorBlocksEngine.paletteFromImageColors(colors)
        let baseHSV = paletteHSV.first ?? .black

        bootstrap.workspaceStore.updateColorPanel { panel in
            panel.mode = .blocks
            panel.baseSource = .image
            panel.baseName = sourceName
            panel.baseHSV = baseHSV
            panel.basePaletteHSV = paletteHSV
            // Neutral controls show the extracted colors, not the previous palette's lighting treatment.
            panel.blocksLightness = 50
            panel.blocksSaturation = 50
            panel.contrast = 50
            panel.contrastHue = 0
            panel.lightingStrength = 0
        }
        refreshLightweight()
        showStatus(.init(kind: .success, message: "已从图片提取色块"))
        return true
    }

    func setColorPanelLightness(_ value: Float) {
        bootstrap.workspaceStore.updateColorPanel { panel in
            let snapped = ColorBlocksEngine.snapValue(value, enabled: panel.snapThreeStops)
            if panel.mode == .picker {
                panel.pickerLightness = min(max(snapped, 0), 100)
            } else {
                panel.blocksLightness = min(max(snapped, 0), 100)
            }
        }
        if workspace.colorPanel.mode == .picker {
            applyPickerColorFromPanel()
        } else {
            refreshColorPanelOnly()
        }
    }

    func setColorPanelSaturation(_ value: Float) {
        bootstrap.workspaceStore.updateColorPanel { panel in
            let snapped = ColorBlocksEngine.snapValue(value, enabled: panel.snapThreeStops)
            if panel.mode == .picker {
                panel.pickerSaturation = min(max(snapped, 0), 100)
            } else {
                panel.blocksSaturation = min(max(snapped, 0), 100)
            }
        }
        if workspace.colorPanel.mode == .picker {
            applyPickerColorFromPanel()
        } else {
            refreshColorPanelOnly()
        }
    }

    func setColorPanelContrast(_ value: Float) {
        bootstrap.workspaceStore.updateColorPanel { panel in
            panel.contrast = min(max(value, 0), 100)
        }
        refreshColorPanelOnly()
    }

    func setColorPanelContrastHue(_ value: Float) {
        bootstrap.workspaceStore.updateColorPanel { panel in
            panel.contrastHue = min(max(value, 0), 100)
        }
        refreshColorPanelOnly()
    }

    func setColorPanelLightingHue(_ value: Float) {
        bootstrap.workspaceStore.updateColorPanel { panel in
            panel.lightingHue = ColorBlocksEngine.wrapHue(value)
        }
        if workspace.colorPanel.mode == .picker {
            applyPickerColorFromPanel()
        } else {
            refreshColorPanelOnly()
        }
    }

    func setColorPanelLightingStrength(_ value: Float) {
        bootstrap.workspaceStore.updateColorPanel { panel in
            panel.lightingStrength = min(max(value, 0), 100)
        }
        if workspace.colorPanel.mode == .picker {
            applyPickerColorFromPanel()
        } else {
            refreshColorPanelOnly()
        }
    }

    func setColorPanelSnapThreeStops(_ enabled: Bool) {
        bootstrap.workspaceStore.updateColorPanel { panel in
            panel.snapThreeStops = enabled
            panel.pickerLightness = ColorBlocksEngine.snapValue(panel.pickerLightness, enabled: enabled)
            panel.pickerSaturation = ColorBlocksEngine.snapValue(panel.pickerSaturation, enabled: enabled)
            panel.blocksLightness = ColorBlocksEngine.snapValue(panel.blocksLightness, enabled: enabled)
            panel.blocksSaturation = ColorBlocksEngine.snapValue(panel.blocksSaturation, enabled: enabled)
        }
        if workspace.colorPanel.mode == .picker {
            applyPickerColorFromPanel()
        } else {
            refreshColorPanelOnly()
        }
    }

    func setColorPickerHue(_ hue: Float) {
        bootstrap.workspaceStore.updateColorPanel { panel in
            panel.pickerHue = ColorBlocksEngine.wrapHue(hue)
        }
        applyPickerColorFromPanel()
    }

    func setColorPickerPoint(x: Float, y: Float) {
        bootstrap.workspaceStore.updateColorPanel { panel in
            panel.pickerX = min(max(x, 0), 1)
            panel.pickerY = min(max(y, 0), 1)
        }
        applyPickerColorFromPanel()
    }

    func setQuickColorPickerHue(_ hue: Float) {
        guard var state = quickColorPickerDraftState ?? quickColorPickerState else { return }
        state.panel.pickerHue = ColorBlocksEngine.wrapHue(hue)
        previewQuickColorPickerState(state)
    }

    func setQuickColorPickerPoint(x: Float, y: Float) {
        guard var state = quickColorPickerDraftState ?? quickColorPickerState else { return }
        state.panel.pickerX = min(max(x, 0), 1)
        state.panel.pickerY = min(max(y, 0), 1)
        previewQuickColorPickerState(state)
    }

    func setQuickColorPickerRecentBrushSelectionCount(_ count: Int) {
        let clampedCount = max(count, 0)
        guard recentBrushAdjustmentSelectedCount != clampedCount else {
            return
        }
        recentBrushAdjustmentSelectedCount = clampedCount
        syncRecentBrushAdjustmentState()
    }

    func setQuickColorPickerRecentBrushOpacity(_ opacity: Float) {
        let clampedOpacity = min(max(opacity, 0), 1)
        guard !recentBrushAdjustmentValuesMatch(recentBrushAdjustmentOpacity, clampedOpacity) else {
            return
        }
        recentBrushAdjustmentOpacity = clampedOpacity
        syncRecentBrushAdjustmentState(showsSelectionHighlight: false)
    }

    func setQuickColorPickerRecentBrushBrightness(_ brightness: Float) {
        let clampedBrightness = min(max(brightness, -1), 1)
        guard !recentBrushAdjustmentValuesMatch(recentBrushAdjustmentBrightness, clampedBrightness) else {
            return
        }
        recentBrushAdjustmentBrightness = clampedBrightness
        syncRecentBrushAdjustmentState(showsSelectionHighlight: false)
    }

    func setQuickColorPickerRecentBrushSaturation(_ saturation: Float) {
        let clampedSaturation = min(max(saturation, -1), 1)
        guard !recentBrushAdjustmentValuesMatch(recentBrushAdjustmentSaturation, clampedSaturation) else {
            return
        }
        recentBrushAdjustmentSaturation = clampedSaturation
        syncRecentBrushAdjustmentState(showsSelectionHighlight: false)
    }

    func setQuickColorPickerRecentBrushSelectionEditing(_ isEditing: Bool) {
        guard isRecentBrushSelectionHighlightActive != isEditing else {
            return
        }
        isRecentBrushSelectionHighlightActive = isEditing
        syncRecentBrushAdjustmentState(showsSelectionHighlight: isEditing)
    }

    func setQuickColorPickerRecentBrushOpacityEditing(_ isEditing: Bool) {
        guard isEditing || isRecentBrushSelectionHighlightActive else {
            return
        }
        if isEditing {
            isRecentBrushSelectionHighlightActive = false
        }
        syncRecentBrushAdjustmentState(showsSelectionHighlight: false)
    }

    func resetColorPanel() {
        imagePaletteExtractor.cancel()
        bootstrap.workspaceStore.updateColorPanel { state in
            if state.mode == .picker {
                let selectedColor = workspace.toolSession.selectedColor
                var panel = ColorPanelState.stageOneDefault
                ColorBlocksEngine.syncPicker(to: selectedColor, state: &panel)
                panel.baseHSV = ColorBlocksEngine.rgbToHsv(selectedColor)
                panel.mode = .picker
                state = panel
            } else {
                state.blocksLightness = 50
                state.blocksSaturation = 50
                state.contrast = 50
                state.contrastHue = 0
                state.lightingHue = 0
                state.lightingStrength = 0
            }
        }
        refreshColorPanelOnly()
        showStatus(.init(kind: .success, message: "已重置色彩面板"))
    }

    func selectColorBlock(at index: Int) {
        let palette = ColorBlocksEngine.renderPalette(for: workspace.colorPanel)
        guard palette.indices.contains(index) else { return }
        rememberReferenceImagePreviousColor(before: palette[index])
        bootstrap.workspaceStore.updateToolSession { session in
            session.commitSelectedColor(palette[index])
        }
        refreshColorPanelOnly(includeSelectedColor: true)
    }

    func sampleColor(at point: CanvasPoint) {
        ideationBranchActivityHandler?()
        do {
            let eyedropperSettings = workspace.toolSession.eyedropper
            let id = UUID()
            eyedropperRequestID = id
            let version = documentSession.version
            let contentRevision = canvasContentRevision
            let selectedColor = workspace.toolSession.selectedColor
            let requestedTool = workspace.toolSession.activeTool
            let ticket = try bootstrap.eyedropperSampler.enqueueVisibleColor(
                at: point,
                document: workspace.document,
                layerSurfaceStore: bootstrap.layerSurfaceStore,
                metal: bootstrap.metalContext, settings: eyedropperSettings,
                contentTextureForLayer: { [weak self] layerID in
                    self?.bootstrap.strokeEngine.displayTexture(for: layerID)
                },
                displayTextureForLayer: { [weak self] layerID in
                    self?.brushDisplayTexture(for: layerID)
                }
            )
            isEyedropperSampling = true
            Task { [weak self] in
                defer { if self?.eyedropperRequestID == id { self?.isEyedropperSampling = false } }
                do {
                    let snapshot = try await Task.detached(priority: .userInitiated) { try ticket.read() }.value
                    guard let self, self.eyedropperRequestID == id, self.documentSession.version == version,
                          self.canvasContentRevision == contentRevision,
                          self.workspace.toolSession.selectedColor == selectedColor,
                          self.workspace.toolSession.activeTool == requestedTool else { return }
                    let sampledColor = self.bootstrap.eyedropperSampler.sampledColor(from: snapshot, settings: eyedropperSettings)
            self.rememberReferenceImagePreviousColor(before: sampledColor)
            bootstrap.workspaceStore.updateToolSession { session in
                session.commitSelectedColor(sampledColor)
            }
            bootstrap.workspaceStore.updateColorPanel { panel in
                ColorBlocksEngine.syncPicker(to: sampledColor, state: &panel)
                if panel.mode == .picker {
                    panel.baseHSV = ColorBlocksEngine.rgbToHsv(sampledColor)
                    panel.baseSource = .synced
                    panel.baseName = ""
                }
            }
            refreshColorPanelOnly(includeSelectedColor: true)
            let isOilPaintCandidate = workspace.toolSession.brush.oilPaint.isEnabled
                && workspace.toolSession.brush.effectivePaintJitterAmount > 0.001
            showStatus(.init(
                kind: .success,
                message: isOilPaintCandidate ? "已吸取颜色并设为待沾色" : "已吸取颜色"
            ))
            if eyedropperSettings.returnsToPreviousTool,
               workspace.toolSession.activeTool == .eyedropper {
                selectTool(previousToolBeforeEyedropper ?? .brush)
            }
                } catch {
                    guard let self, self.eyedropperRequestID == id else { return }
                    self.showStatus(.init(kind: .error, message: error.localizedDescription))
                }
            }

        } catch {
            isEyedropperSampling = false
            showStatus(.init(kind: .error, message: error.localizedDescription))
        }
    }

    func setEyedropperSampleSize(_ sampleSize: EyedropperSampleSize) {
        guard workspace.toolSession.eyedropper.sampleSize != sampleSize else { return }
        bootstrap.workspaceStore.updateToolSession { session in
            session.eyedropper.sampleSize = sampleSize
        }
        refreshLightweight()
    }

    func setEyedropperSampleStatistic(_ statistic: EyedropperSampleStatistic) {
        guard workspace.toolSession.eyedropper.statistic != statistic else { return }
        bootstrap.workspaceStore.updateToolSession { session in
            session.eyedropper.statistic = statistic
        }
        refreshLightweight()
    }

    func setEyedropperSampleSource(_ source: EyedropperSampleSource) {
        guard workspace.toolSession.eyedropper.source != source else { return }
        bootstrap.workspaceStore.updateToolSession { session in
            session.eyedropper.source = source
        }
        refreshLightweight()
    }

    func setEyedropperPreservesTransparency(_ enabled: Bool) {
        guard workspace.toolSession.eyedropper.preservesTransparency != enabled else { return }
        bootstrap.workspaceStore.updateToolSession { session in
            session.eyedropper.preservesTransparency = enabled
        }
        refreshLightweight()
    }

    func setEyedropperReturnsToPreviousTool(_ enabled: Bool) {
        guard workspace.toolSession.eyedropper.returnsToPreviousTool != enabled else { return }
        bootstrap.workspaceStore.updateToolSession { session in
            session.eyedropper.returnsToPreviousTool = enabled
        }
        refreshLightweight()
    }

    private func applyPickerColorFromPanel() {
        let color = ColorBlocksEngine.pickerColor(from: bootstrap.workspaceStore.state.colorPanel)
        rememberReferenceImagePreviousColor(before: color)
        bootstrap.workspaceStore.updateToolSession { session in
            session.commitSelectedColor(color)
        }
        refreshColorPanelOnly(includeSelectedColor: true)
    }

    func armQuickColorPickerShortcutIfNeeded() {
        ideationBranchActivityHandler?()
        isQuickColorPickerShortcutActive = true
        guard quickColorPickerState == nil else { return }
        presentQuickColorPickerIfPossible()
    }

    func cancelQuickColorPickerShortcut() {
        isQuickColorPickerShortcutActive = false
        if quickColorPickerState != nil {
            commitQuickColorPickerSelectionIfNeeded()
            quickColorPickerState = nil
            quickColorPickerDraftState = nil
            isRecentBrushSelectionHighlightActive = false
            syncRecentBrushAdjustmentState(showsSelectionHighlight: false)
        }
    }

    func presentQuickColorPickerIfPossible() {
        guard let anchorPoint = lastCanvasHoverPoint else { return }

        var panel = workspace.colorPanel
        panel.mode = .picker
        let selectedColor = workspace.toolSession.selectedColor
        ColorBlocksEngine.syncPicker(to: selectedColor, state: &panel)
        panel.baseHSV = ColorBlocksEngine.rgbToHsv(selectedColor)
        let recentBrushSelectionLimit = currentRecentBrushAdjustmentLimit()
        recentBrushAdjustmentSelectedCount = Self.resolvedRecentBrushAdjustmentSelectionCount(
            preferredCount: recentBrushAdjustmentSelectedCount,
            limit: recentBrushSelectionLimit
        )

        let state = QuickColorPickerState(
            anchorPoint: anchorPoint,
            panel: panel,
            recentBrushSelectionCount: recentBrushAdjustmentSelectedCount,
            recentBrushSelectionLimit: recentBrushSelectionLimit,
            recentBrushOpacity: recentBrushAdjustmentOpacity,
            recentBrushBrightness: recentBrushAdjustmentBrightness,
            recentBrushSaturation: recentBrushAdjustmentSaturation
        )
        quickColorPickerDraftState = state
        quickColorPickerState = state
        isRecentBrushSelectionHighlightActive = false
        // Opening the HUD is presentation-only. Recent-brush Metal replay is
        // performed only after the user changes one of its adjustment controls.
        // Keeping it out of this key-down path makes HUD presentation constant-time.
    }

    private func previewQuickColorPickerState(_ state: QuickColorPickerState) {
        quickColorPickerDraftState = state
        let color = ColorBlocksEngine.pickerColor(from: state.panel)
        colorPanelProxy.selectedColor = color
    }

    private func commitQuickColorPickerSelectionIfNeeded() {
        guard let state = quickColorPickerDraftState ?? quickColorPickerState else { return }
        let color = ColorBlocksEngine.pickerColor(from: state.panel)

        rememberReferenceImagePreviousColor(before: color)
        bootstrap.workspaceStore.updateToolSession { session in
            session.commitSelectedColor(color)
        }
        bootstrap.workspaceStore.updateColorPanel { panel in
            guard panel.mode == .picker else { return }
            panel.pickerHue = state.panel.pickerHue
            panel.pickerX = state.panel.pickerX
            panel.pickerY = state.panel.pickerY
            panel.baseHSV = ColorBlocksEngine.rgbToHsv(color)
            panel.baseSource = .synced
            panel.baseName = ""
        }
        refreshColorPanelOnly(includeSelectedColor: true)
    }
}
